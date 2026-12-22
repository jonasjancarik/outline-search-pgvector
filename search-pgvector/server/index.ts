import { request } from "node:http";
import { escape } from "es-toolkit/compat";
import { Op, QueryTypes } from "sequelize";
import { SearchableModel } from "@shared/types";
import Document from "@server/models/Document";
import type User from "@server/models/User";
import Logger from "@server/logging/Logger";
import { sequelize } from "@server/storage/database";
import type { SearchOptions, SearchResponse } from "@server/utils/BaseSearchProvider";
import { PluginManager, Hook } from "@server/utils/PluginManager";
import Postgres from "../../search-postgres/server/PostgresSearchProvider";
import config from "../plugin.json";

type Hit = { id: string; score: number; snippet: string; revision: number };

function embed(query: string): Promise<string> {
  return new Promise((resolve, reject) => {
    const req = request({
      socketPath: "/run/svj/embed.sock", method: "POST",
      signal: AbortSignal.timeout(1500),
    }, (response) => {
      let body = "";
      response.on("data", chunk => { body += chunk; });
      response.on("error", reject);
      response.on("end", () => {
        try {
          const vector = JSON.parse(body);
          if (response.statusCode !== 200 || !Array.isArray(vector) ||
              vector.length !== 768 || !vector.every(Number.isFinite) ||
              !vector.some(Boolean)) {
            throw new Error("Invalid embedding");
          }
          resolve(JSON.stringify(vector));
        } catch (err) {
          reject(err);
        }
      });
    });
    req.on("error", reject);
    req.end(query);
  });
}

export class PgVector extends Postgres {
  id = "pgvector";
  embedQuery = embed;

  async index(...[kind, item]: Parameters<Postgres["index"]>) {
    if (kind === SearchableModel.Document) {
      await sequelize.query("SELECT svj.refresh($1)", { bind: [item.id] });
    }
  }

  async searchForUser(user: User, options: SearchOptions = {}): Promise<SearchResponse> {
    const { query, limit = 15, offset = 0 } = options;
    if (!query?.trim() || options.sort || options.share || query.includes('"')) {
      return super.searchForUser(user, options);
    }
    const vector = /\d/.test(query) ? null : await this.embedQuery(query).catch(() => {
      Logger.warn("EmbeddingGemma unavailable, using lexical search");
      return null;
    });
    const allowed = await Document.unscoped().findAll({
      where: await PgVector.buildWhere(user, options),
      attributes: ["id"], useMaster: true,
    });
    const hits = await sequelize.query<Hit>(
      "SELECT * FROM svj.search($1::uuid[], $2, $3::vector)",
      { bind: [allowed.map(d => d.id), query, vector], type: QueryTypes.SELECT, useMaster: true }
    );
    const page = hits.slice(offset, offset + limit);
    const documents = await Document.withMembershipScope(user.id, { includeDrafts: true }).findAll({
      where: { [Op.and]: [await PgVector.buildWhere(user, options), { id: page.map(h => h.id) }] },
      useMaster: true,
    });
    const results = page.flatMap(hit => {
      const document = documents.find(d => d.id === hit.id && d.revisionCount === hit.revision);
      return document ? [{ document, ranking: hit.score, context: escape(hit.snippet) }] : [];
    });
    return { results, total: results.length === page.length ? hits.length : results.length };
  }
}

PluginManager.add([{ ...config, type: Hook.SearchProvider, value: new PgVector() }]);
