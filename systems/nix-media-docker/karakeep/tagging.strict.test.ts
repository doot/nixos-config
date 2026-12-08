import { eq } from "drizzle-orm";
import { beforeEach, expect, it, vi } from "vitest";

import type { InferenceClient } from "@karakeep/shared/inference";
import serverConfig from "@karakeep/shared/config";
import logger from "@karakeep/shared/logger";
import { addLogFields, triggerSearchReindex } from "@karakeep/shared-server";
import { db } from "@karakeep/db";
import {
  bookmarkLinks,
  bookmarkAssets,
  bookmarkTexts,
  bookmarks,
  bookmarkTags,
  tagsOnBookmarks,
  users,
} from "@karakeep/db/schema";
import { BookmarkTypes } from "@karakeep/shared/types/bookmarks";
import { RuleEngine } from "@karakeep/trpc/lib/ruleEngine";
import { WebhooksService } from "@karakeep/trpc/models/webhooks.service";

import { runTagging } from "./tagging";

vi.hoisted(() => vi.stubEnv("INFERENCE_LINKS_EXISTING_TAGS_ONLY", "true"));
vi.mock("@karakeep/db", async () => ({
  db: (await import("@karakeep/db/drizzle")).getInMemoryDB(true),
}));
vi.mock("@karakeep/shared-server", () => ({
  addLogFields: vi.fn(),
  setSpanAttributes: vi.fn(),
  triggerSearchReindex: vi.fn(),
  ASSET_TYPES: { IMAGE_GIF: "image/gif" },
  readAsset: vi.fn(async () => ({
    asset: Buffer.from("fixture"),
    metadata: { contentType: "image/png" },
  })),
}));
vi.mock("@karakeep/shared/vectorStore", () => ({
  getVectorStoreClient: () => null,
}));
vi.mock("@karakeep/trpc/models/bookmarks", () => ({
  Bookmark: { getBookmarkPlainTextContent: () => "An article about storage." },
}));
vi.mock("@karakeep/trpc/lib/ruleEngine", () => ({
  RuleEngine: { triggerOnEvent: vi.fn() },
}));
vi.mock("@karakeep/trpc/models/webhooks.service", () => ({
  WebhooksService: class {
    triggerWebhook() {}
  },
}));
vi.mock("../../trpc", () => ({}));

const webhook = vi.spyOn(WebhooksService.prototype, "triggerWebhook");
const client = {
  inferFromText: vi.fn<InferenceClient["inferFromText"]>(),
  inferFromImage: vi.fn<InferenceClient["inferFromImage"]>(),
  generateEmbeddingFromText:
    vi.fn<InferenceClient["generateEmbeddingFromText"]>(),
};
function run(bookmarkId = "link") {
  return runTagging(
    bookmarkId,
    {
      id: "job",
      data: { bookmarkId, type: "tag" },
      priority: 0,
      runNumber: 1,
      abortSignal: new AbortController().signal,
    },
    client,
  );
}
function reply(tags: string[]) {
  return { response: JSON.stringify({ tags }), totalTokens: 1 };
}
function attachments() {
  return db
    .select({ id: tagsOnBookmarks.tagId, by: tagsOnBookmarks.attachedBy })
    .from(tagsOnBookmarks)
    .where(eq(tagsOnBookmarks.bookmarkId, "link"))
    .orderBy(tagsOnBookmarks.tagId)
    .all();
}

beforeEach(() => {
  vi.resetAllMocks();
  db.delete(tagsOnBookmarks).run();
  db.delete(bookmarkLinks).run();
  db.delete(bookmarks).run();
  db.delete(bookmarkTags).run();
  db.delete(users).run();
  db.insert(users)
    .values([
      {
        id: "owner",
        name: "Owner",
        email: "owner@example.invalid",
        curatedTagIds: ["selected", "other-user"],
      },
      { id: "other", name: "Other", email: "other@example.invalid" },
    ])
    .run();
  db.insert(bookmarks)
    .values({ id: "link", userId: "owner", type: BookmarkTypes.LINK })
    .run();
  db.insert(bookmarkLinks)
    .values({
      id: "link",
      url: "https://example.invalid/article",
      description: "Test article",
      readerViewStatus: "readable",
    })
    .run();
  db.insert(bookmarkTags)
    .values([
      { id: "selected", name: "File Systems", userId: "owner" },
      { id: "unselected", name: "file-systems", userId: "owner" },
      { id: "manual", name: "Mine", userId: "owner" },
      { id: "other-user", name: "Foreign", userId: "other" },
    ])
    .run();
  db.insert(tagsOnBookmarks)
    .values({ bookmarkId: "link", tagId: "manual", attachedBy: "human" })
    .run();
});

function selectIds(ids: string[] | null) {
  db.update(users)
    .set({ curatedTagIds: ids })
    .where(eq(users.id, "owner"))
    .run();
}
function keepPriorAiTag() {
  db.insert(bookmarkTags)
    .values({ id: "old-ai", name: "Previous", userId: "owner" })
    .run();
  db.insert(tagsOnBookmarks)
    .values({ bookmarkId: "link", tagId: "old-ai", attachedBy: "ai" })
    .run();
}
async function expectNoTagWrite() {
  const before = attachments();
  await run();
  expect(attachments()).toEqual(before);
  expect(RuleEngine.triggerOnEvent).not.toHaveBeenCalled();
  expect(webhook).not.toHaveBeenCalled();
  expect(triggerSearchReindex).not.toHaveBeenCalled();
}
function tagInventory() {
  return db
    .select({
      id: bookmarkTags.id,
      name: bookmarkTags.name,
      owner: bookmarkTags.userId,
    })
    .from(bookmarkTags)
    .orderBy(bookmarkTags.id)
    .all();
}

it("attaches the existing owner IDs for astronomy and plastic_pollution", async () => {
  db.insert(bookmarkTags)
    .values([
      { id: "stars", name: "Astronomy", userId: "owner" },
      { id: "plastic", name: "Plastic pollution", userId: "owner" },
      { id: "not-offered", name: "astronomy", userId: "owner" },
      { id: "foreign-plastic", name: "plastic_pollution", userId: "other" },
    ])
    .run();
  selectIds(["stars", "plastic", "foreign-plastic", "selected", "unselected"]);
  const inventory = tagInventory();
  client.inferFromText.mockResolvedValue(
    reply([
      "astronomy",
      "plastic_pollution",
      "plastic-pollution",
      "FILE_SYSTEMS",
      "Invented",
    ]),
  );
  await run();
  const [prompt] = client.inferFromText.mock.calls[0];
  expect(prompt).toContain("Astronomy");
  expect(prompt).toContain("Plastic pollution");
  expect(attachments()).toEqual([
    { id: "manual", by: "human" },
    { id: "plastic", by: "ai" },
    { id: "stars", by: "ai" },
  ]);
  expect(tagInventory()).toEqual(inventory);
});

const one = ["selected"];
const both = ["selected", "unselected"]; // File Systems and file-systems
it.each([
  ["both collide", both, both, "file_systems"],
  ["one is deselected", both, one, "file_systems"],
  ["one is deleted", both, both, "file_systems", true],
  ["a new selected ID collides", one, both, "file_systems"],
  ["the offered exact ID is gone", both, one, "file-systems"],
  ["the current exact ID was not offered", one, both, "file-systems"],
] as const)(
  "does not guess when %s",
  async (_why, offered, current, proposal, removeSibling: boolean = false) => {
    selectIds(offered);
    keepPriorAiTag();
    client.inferFromText.mockImplementation(async () => {
      selectIds(current);
      if (removeSibling)
        db.delete(bookmarkTags).where(eq(bookmarkTags.id, "unselected")).run();
      return reply([proposal]);
    });
    await expectNoTagWrite();
    expect(client.inferFromText).toHaveBeenCalledTimes(1);
  },
);

it.each([
  { proposal: "File Systems", expected: "selected" },
  { proposal: "file-systems", expected: "unselected" },
])(
  "uses the exact ID even when normalized names collide: $proposal",
  async ({ proposal, expected }) => {
    selectIds(both);
    keepPriorAiTag();
    client.inferFromText.mockResolvedValue(reply([proposal, "file_systems"]));
    await run();
    expect(attachments()).toEqual([
      { id: "manual", by: "human" },
      { id: expected, by: "ai" },
    ]);
  },
);

it("keeps a stable exact winner when another ID joins its collision group", async () => {
  selectIds(one);
  client.inferFromText.mockImplementation(async () => {
    selectIds(both);
    return reply(["File Systems"]);
  });
  await run();
  expect(attachments()).toEqual([
    { id: "manual", by: "human" },
    { id: "selected", by: "ai" },
  ]);
});

it.each([
  ["École", "é_cole", "École", false],
  ["École", "École", "École", true],
  ["Café", "C-A_fé", "café", true],
  ["---", "___", "", false],
] as const)(
  "checks the generated SQLite key for %s ← %s",
  async (name, proposal, dbKey, accepted) => {
    db.update(bookmarkTags)
      .set({ name })
      .where(eq(bookmarkTags.id, "selected"))
      .run();
    expect(
      db
        .select({ key: bookmarkTags.normalizedName })
        .from(bookmarkTags)
        .where(eq(bookmarkTags.id, "selected"))
        .get()?.key,
    ).toBe(dbKey);
    client.inferFromText.mockResolvedValue(reply([proposal]));
    await run();
    expect(attachments()).toEqual([
      { id: "manual", by: "human" },
      ...(accepted ? [{ id: "selected", by: "ai" }] : []),
    ]);
  },
);

it("declines a JS-key collision even when only one row has the matching SQLite key", async () => {
  db.update(bookmarkTags)
    .set({ name: "École" })
    .where(eq(bookmarkTags.id, "selected"))
    .run();
  db.update(bookmarkTags)
    .set({ name: "école" })
    .where(eq(bookmarkTags.id, "unselected"))
    .run();
  selectIds(both);
  client.inferFromText.mockResolvedValue(reply(["é_cole"]));
  await expectNoTagWrite();
  expect(client.inferFromText).toHaveBeenCalledTimes(1);
});

it("attaches only selected owner IDs, never creates model-supplied names", async () => {
  selectIds(["selected", "manual", "other-user"]);
  client.inferFromText.mockResolvedValue(
    reply([
      "File Systems",
      "File Systems",
      "file-systems",
      "Invented",
      "Foreign",
      "Mine",
    ]),
  );
  await run();
  expect(
    db.select({ name: bookmarkTags.name }).from(bookmarkTags).all(),
  ).toHaveLength(4);
  expect(attachments()).toEqual([
    { id: "manual", by: "human" },
    { id: "selected", by: "ai" },
  ]);
  expect(triggerSearchReindex).toHaveBeenCalledTimes(1);
  expect(webhook).toHaveBeenCalledTimes(1);
  expect(RuleEngine.triggerOnEvent).toHaveBeenCalledTimes(1);
});

it.each([null, [], ["missing", "other-user"]].map((ids) => ({ ids })))(
  "makes no model call without selected owner tags: $ids",
  async ({ ids }) => {
    selectIds(ids);
    client.inferFromText.mockResolvedValue(reply(["Invented"]));
    await run();
    expect(client.inferFromText).not.toHaveBeenCalled();
    expect(attachments()).toEqual([{ id: "manual", by: "human" }]);
  },
);

it("does not process notes, image or PDF uploads, or unclassified/non-article links", async () => {
  db.insert(bookmarks)
    .values([
      { id: "note", userId: "owner", type: BookmarkTypes.TEXT },
      { id: "image", userId: "owner", type: BookmarkTypes.ASSET },
      { id: "pdf", userId: "owner", type: BookmarkTypes.ASSET },
    ])
    .run();
  db.insert(bookmarkTexts).values({ id: "note", text: "Note" }).run();
  db.insert(bookmarkAssets)
    .values([
      { id: "image", assetType: "image", assetId: "image-data" },
      { id: "pdf", assetType: "pdf", assetId: "pdf-data", content: "PDF" },
    ])
    .run();
  client.inferFromText.mockResolvedValue(reply([]));
  client.inferFromImage.mockResolvedValue(reply([]));
  for (const id of ["note", "pdf", "image"]) await run(id);
  for (const status of [
    null,
    "uncertain",
    "not_readable",
    "unavailable",
  ] as const) {
    db.update(bookmarkLinks).set({ readerViewStatus: status }).run();
    await run();
  }
  expect(client.inferFromText).not.toHaveBeenCalled();
  expect(client.inferFromImage).not.toHaveBeenCalled();
});

it.each([
  { proposed: [] },
  {
    proposed: [
      "Invented",
      "File System",
      "#File Systems",
      "file\tsystems",
      "file.systems",
      "filesystems!",
    ],
  },
])(
  "preserves existing associations on abstention or no match: $proposed",
  async ({ proposed }) => {
    keepPriorAiTag();
    const inventory = tagInventory();
    client.inferFromText.mockResolvedValue(reply(proposed));
    await expectNoTagWrite();
    const [prompt, { schema }] = client.inferFromText.mock.calls[0];
    expect(prompt).toContain("[File Systems]");
    expect(prompt).not.toContain("Foreign");
    expect(schema?.safeParse({ tags: [] }).success).toBe(true);
    expect(schema?.safeParse({ tags: ["Invented"] }).success).toBe(true);
    expect(tagInventory()).toEqual(inventory);
  },
);

it.each([
  "deselect",
  "replace",
  "rename",
  "same-key rename",
  "disable",
  "transfer",
  "change tag owner",
  "unreadable",
  "retype",
])("rechecks authority after inference: %s", async (change) => {
  keepPriorAiTag();
  client.inferFromText.mockImplementation(async () => {
    if (change === "deselect") selectIds([]);
    if (change === "disable")
      db.update(users)
        .set({ autoTaggingEnabled: false })
        .where(eq(users.id, "owner"))
        .run();
    if (change === "replace") {
      db.delete(bookmarkTags).where(eq(bookmarkTags.id, "selected")).run();
      db.insert(bookmarkTags)
        .values({ id: "new", name: "File Systems", userId: "owner" })
        .run();
      selectIds(["new"]);
    }
    if (change === "rename" || change === "same-key rename")
      db.update(bookmarkTags)
        .set({ name: change === "rename" ? "Renamed" : "File_systems" })
        .where(eq(bookmarkTags.id, "selected"))
        .run();
    if (change === "transfer")
      db.update(bookmarks)
        .set({ userId: "other" })
        .where(eq(bookmarks.id, "link"))
        .run();
    if (change === "unreadable")
      db.update(bookmarkLinks).set({ readerViewStatus: "uncertain" }).run();
    if (change === "change tag owner")
      db.update(bookmarkTags)
        .set({ userId: "other" })
        .where(eq(bookmarkTags.id, "selected"))
        .run();
    if (change === "retype")
      db.update(bookmarks).set({ type: BookmarkTypes.TEXT }).run();
    return reply(["File Systems", "FILE_SYSTEMS", "Renamed"]);
  });
  await expectNoTagWrite();
  expect(client.inferFromText).toHaveBeenCalledTimes(1);
});

it("keeps literal tag spelling, including a leading hash", async () => {
  db.update(bookmarkTags)
    .set({ name: "#Storage" })
    .where(eq(bookmarkTags.id, "selected"))
    .run();
  client.inferFromText.mockResolvedValue(reply(["#Storage"]));
  await run();
  expect(attachments()).toContainEqual({ id: "selected", by: "ai" });
});

it("keeps proposed names out of strict logging and event fields", async () => {
  const marker = "PRIVATE-TEST-LABEL";
  const info = vi.spyOn(logger, "info");
  try {
    client.inferFromText.mockResolvedValue(reply([marker, "File Systems"]));
    await run();
    expect(attachments()).toContainEqual({ id: "selected", by: "ai" });
    expect(info).toHaveBeenCalledWith(expect.stringContaining("tokens"));
    expect(addLogFields).toHaveBeenCalledWith(
      expect.objectContaining({ "inference.tagging.num_generated_tags": 2 }),
    );
    const records = JSON.stringify([
      info.mock.calls,
      vi.mocked(addLogFields).mock.calls,
    ]);
    expect(records).not.toContain(marker);
    expect(records).not.toContain("File Systems");
  } finally {
    info.mockRestore();
  }
});

it.each(["PRIVATE-TEST invalid", '{"PRIVATE-TEST":0,"tags":null}'])(
  "keeps invalid replies out of strict worker errors (%#)",
  async (response) => {
    client.inferFromText.mockResolvedValue({ response, totalTokens: 1 });
    const error = await run().then(
      () => null,
      (e: Error) => e,
    );
    expect(error).toBeInstanceOf(Error);
    expect(error?.message).toContain("[inference][job]");
    expect(error?.stack).not.toContain("PRIVATE-TEST");
    expect(error?.cause).toBeUndefined();
    expect(attachments()).toEqual([{ id: "manual", by: "human" }]);
  },
);

it("honors the owner's explicit opt-out", async () => {
  db.update(users)
    .set({ autoTaggingEnabled: false })
    .where(eq(users.id, "owner"))
    .run();
  await run();
  expect(client.inferFromText).not.toHaveBeenCalled();
});

it("retains free-form creation when strict mode is disabled", async () => {
  const { inference } = serverConfig;
  const previous = inference.linksExistingTagsOnly;
  try {
    inference.linksExistingTagsOnly = false;
    client.inferFromText.mockResolvedValue(reply(["#New legacy tag "]));
    await run();
    const tag = db
      .select()
      .from(bookmarkTags)
      .where(eq(bookmarkTags.name, "New legacy tag"))
      .get();
    expect(tag?.userId).toBe("owner");
    expect(attachments()).toContainEqual({ id: tag?.id, by: "ai" });
  } finally {
    inference.linksExistingTagsOnly = previous;
  }
});
