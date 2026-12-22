"""Filesystem operations for Hermes skill batches under RestrictSUIDSGID."""

import errno
import os
import shutil
import stat
from contextlib import suppress
from pathlib import Path


def _skill_metadata_matches(src: Path, dst: Path, info: os.stat_result) -> bool:
    def xattrs(path):
        return {key: os.getxattr(path, key, follow_symlinks=False) for key in os.listxattr(path, follow_symlinks=False)}

    copied = dst.lstat()
    return (
        copied.st_mode == info.st_mode
        and copied.st_uid == info.st_uid
        and copied.st_gid == info.st_gid
        and copied.st_mtime_ns == info.st_mtime_ns
        and xattrs(src) == xattrs(dst)
    )


def _copy_skill_node(src: Path, dst: Path, restore_gid: int) -> None:
    info = src.lstat()
    if info.st_uid != os.geteuid() or info.st_gid != restore_gid:
        raise OSError(f"Cannot preserve owner and group for {src}")
    if stat.S_ISDIR(info.st_mode):
        dst.mkdir(mode=(info.st_mode & 0o1777) | 0o700, parents=True)
        if dst.lstat().st_gid != restore_gid:
            raise OSError(f"Cannot inherit group for {src}")
        for entry in src.iterdir():
            _copy_skill_node(entry, dst / entry.name, restore_gid)
        try:
            shutil.copystat(src, dst, follow_symlinks=False)
        except PermissionError as exc:
            # RestrictSUIDSGID denies even a redundant chmod after utime and xattrs.
            if exc.errno != errno.EPERM or not info.st_mode & stat.S_ISGID or not _skill_metadata_matches(src, dst, info):
                raise
            return
    elif stat.S_ISLNK(info.st_mode):
        os.symlink(os.readlink(src), dst)
        shutil.copystat(src, dst, follow_symlinks=False)
    else:
        shutil.copy2(src, dst, follow_symlinks=False)
    # copystat can silently skip xattrs, including access and default ACLs.
    if not _skill_metadata_matches(src, dst, info):
        raise OSError(f"Cannot preserve metadata for {src}")


def copytree(src: Path, dst: Path, *, symlinks: bool) -> Path:
    """Copy a skill or its snapshot without reapplying inherited setgid bits.

    :param src: Skill root or snapshot to copy.
    :param dst: New snapshot or rollback directory.
    :param symlinks: Preserve links inside the tree, as required for rollback.
    :returns: The copied directory.
    :raises ValueError: The caller requested symlink traversal.
    :raises OSError: The copy cannot preserve the skill's metadata.
    """

    def fail(exc: OSError) -> None:
        raise exc

    if not symlinks:
        raise ValueError("Skill copies must preserve symlinks")
    src = src.resolve(strict=True)
    if not stat.S_ISDIR(src.lstat().st_mode):
        raise NotADirectoryError(src)
    # A category-qualified name may introduce missing directories under the snapshot root.
    parent = next(p for p in dst.parents if p.is_dir()).resolve(strict=True)
    # The live tree can be either end of the copy; CLI scratch need not inherit setgid.
    info = src.parent.lstat()
    if not info.st_mode & stat.S_ISGID:
        info = parent.lstat()
    if (
        info.st_mode & stat.S_ISGID
        and all("system.posix_acl_default" not in os.listxattr(p, follow_symlinks=False) for p in (src.parent, parent))
        and any(d.lstat().st_mode & stat.S_ISGID for d, _, _ in src.walk(on_error=fail))
    ):
        _copy_skill_node(src, dst, info.st_gid)
        return dst
    return shutil.copytree(src, dst, symlinks=True)


def rmtree(root: Path, *, ignore_errors: bool = False) -> None:
    """Remove a batch tree, allowing disposal of read-only Nix copies.

    :param root: Directory to remove.
    :param ignore_errors: Use best-effort cleanup only for discarded copies.
    :raises OSError: Strict removal fails.
    """
    if not ignore_errors:
        shutil.rmtree(root)
        return
    # Nix copies retain read-only directories. Never chmod a linked target or a file.
    with suppress(OSError):
        for _, _, _, fd in os.fwalk(root, follow_symlinks=False):
            info = os.fstat(fd)
            if info.st_uid == os.geteuid() and not info.st_mode & stat.S_IWUSR:
                os.fchmod(fd, stat.S_IRWXU)
    shutil.rmtree(root, ignore_errors=True)
