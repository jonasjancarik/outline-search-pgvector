import { vi } from "vitest";
import { sequelize } from "@server/storage/database";
import {
  CollectionPermission,
  DocumentPermission,
  SearchableModel,
  TeamPreference,
} from "@shared/types";
import { UserMembership, GroupMembership } from "@server/models";
import {
  buildUser,
  buildGroup,
  buildGroupUser,
  buildApiKey,
  buildCollection,
  buildDocument,
} from "@server/test/factories";
import { getTestServer } from "@server/test/support";
import {
  callMcpTool,
  mcpHeaders,
  mcpRequest,
  parseMcpResponse,
  parseMcpListContent,
} from "@server/test/McpHelper";
import SearchProviderManager from "@server/utils/SearchProviderManager";

import type { PgVector } from "./index";
const server = getTestServer();
afterEach(() => {
  vi.restoreAllMocks();
});

it.runIf(process.env.SEARCH_PROVIDER === "pgvector")(
  "checks private collection access via web and read-only MCP after revocation",
  async () => {
    const provider = SearchProviderManager.getProvider();
    expect(provider.id).toBe("pgvector");
    // Only the query vector is synthetic. HTTP, user scopes and database filters are real.
    vi.spyOn(provider as PgVector, "embedQuery").mockResolvedValue(
      JSON.stringify(Array(768).fill(1))
    );
    const owner = await buildUser();
    const teamId = owner.teamId;
    owner.team.setPreference(TeamPreference.MCP, true);
    await owner.team.save();
    const reader = await buildUser({ teamId });
    const key = await buildApiKey({
      userId: reader.id,
      scope: ["/api/documents.list", "/api/documents.info"],
    });
    const token = key.value!;
    const { body } = mcpRequest("tools/list");
    const response = await server.post("/mcp/", {
      headers: mcpHeaders(token),
      body,
    });
    expect(response.status).toBe(200);
    const list = await parseMcpResponse(response);
    expect(
      (list!.result as { tools: { name: string }[] }).tools
        .map((t) => t.name)
        .sort()
    ).toEqual(["fetch", "list_documents"]);
    const write = await callMcpTool(server, token, "create_document", {
      title: "Denied",
    });
    expect(write?.error ?? write?.result?.isError).toBeTruthy();
    const collection = await buildCollection({
      userId: owner.id,
      teamId,
      permission: null,
    });
    const base = { userId: owner.id, teamId, collectionId: collection.id };
    const query = "EXAMPLE-481";
    const doc = await buildDocument({
      ...base,
      title: "Confidential",
      text: query + " secrettext",
    });
    const draft = await buildDocument({
      ...base,
      title: "Unpublished",
      text: query,
      publishedAt: null,
    });
    for (const item of [doc, draft])
      await provider.index(SearchableModel.Document, item);
    await sequelize.query(
      "INSERT INTO svj.embedding SELECT DISTINCT fingerprint,svj.model(),array_fill(1::real,ARRAY[768])::vector FROM svj.passage WHERE doc IN ($1,$2) ON CONFLICT DO NOTHING",
      { bind: [doc.id, draft.id] }
    );
    async function check(visible: boolean, collectionVisible = visible) {
      const filtered = await callMcpTool(server, token, "list_documents", {
        query,
        collectionId: collection.id,
      });
      expect(JSON.stringify(filtered).includes("secrettext")).toBe(
        collectionVisible
      );

      const info = await server.post("/api/documents.info", reader, {
        body: { id: doc.id },
      });
      expect(visible ? [200] : [403, 404]).toContain(info.status);
      const fetch = await callMcpTool(server, token, "fetch", {
        resource: "document",
        id: doc.id,
      });
      expect(JSON.stringify(fetch).includes("secrettext")).toBe(visible);
      for (const query of ["EXAMPLE-481", "unrelatedsemanticquery"]) {
        const res = await server.post("/api/documents.search", reader, {
          body: { query },
        });
        expect(res.status).toBe(200);
        const web = await res.json();
        expect(
          web.data.map((r: { document: { id: string } }) => r.document.id),
          query
        ).toEqual(visible ? [doc.id] : []);
        expect(web.pagination.total).toBe(Number(visible));
        const search = await callMcpTool(server, token, "list_documents", {
          query,
        });
        expect(search?.result?.isError).toBeFalsy();
        expect(
          parseMcpListContent<{ document: { id: string } }>(
            search?.result?.content
          ).map((r) => r.document.id)
        ).toEqual(visible ? [doc.id] : []);
        expect(JSON.stringify([web, search]).includes("secrettext")).toBe(
          visible
        );
        expect(JSON.stringify([web, search]).includes("Confidential")).toBe(
          visible
        );
      }
    }
    await check(false);
    const grant = await UserMembership.create({
      userId: reader.id,
      collectionId: collection.id,
      permission: CollectionPermission.Read,
      createdById: owner.id,
    });
    await check(true);
    await grant.destroy();
    await check(false);
    const direct = await UserMembership.create({
      userId: reader.id,
      documentId: doc.id,
      permission: DocumentPermission.Read,
      createdById: owner.id,
    });
    await check(true, false);
    await direct.destroy();
    await check(false);
    const group = await buildGroup({ teamId, userId: owner.id });
    await GroupMembership.create({
      groupId: group.id,
      collectionId: collection.id,
      permission: CollectionPermission.Read,
      createdById: owner.id,
    });
    const member = await buildGroupUser({
      teamId,
      userId: reader.id,
      groupId: group.id,
    });
    await check(true);
    await member.destroy();
    await check(false);
  },
  30000
);

it.runIf(process.env.SEARCH_PROVIDER === "pgvector")(
  "ranks recurring identifier entries and literal names ahead of incidental matches",
  async () => {
    const provider = SearchProviderManager.getProvider() as PgVector;
    const owner = await buildUser();
    const base = { teamId: owner.teamId, userId: owner.id };
    const register = await buildDocument({
      ...base,
      title: "Register",
      text:
        "REF-893 pending\n\nREF-893 updated\n\nREF-893 done\n\n" +
        "details ".repeat(1200),
    });
    const note = await buildDocument({
      ...base,
      title: "Note",
      text: "See REF-893",
    });
    const named = await buildDocument({
      ...base,
      title: "Pine Grove",
      text: "Supplier",
    });
    for (const d of [register, note, named])
      await provider.index(SearchableModel.Document, d);
    const search = async (query: string) =>
      (await provider.searchForUser(owner, { query })).results.map(
        (r) => r.document.id
      );
    expect(await search("REF-893")).toEqual([register.id, note.id]);
    vi.spyOn(provider, "embedQuery").mockResolvedValue(
      JSON.stringify(Array(768).fill(1))
    );
    await sequelize.query(
      "INSERT INTO svj.embedding SELECT DISTINCT fingerprint,svj.model(),array_fill(1::real,ARRAY[768])::vector FROM svj.passage WHERE doc=$1 ON CONFLICT DO NOTHING",
      { bind: [note.id] }
    );
    expect(await search("pine grove")).toEqual([named.id, note.id]);
  }
);
