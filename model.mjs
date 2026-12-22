import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { createInterface } from 'node:readline';
import { resolve } from 'node:path';

export const runtime = process.env.SVJ_MODULES || resolve(import.meta.dirname, "node_modules");
const sha = 'b5ce9d77a3fc4b3b39ccb5643c36777911cc4eb46a66962eadfa3f5f60490d63';
export async function loadModel(gpu = 'metal') {
  const modelPath = process.env.SVJ_MODEL;
  if (!modelPath) throw Error("Set SVJ_MODEL to the local EmbeddingGemma Q8_0 GGUF");
  if (createHash('sha256').update(readFileSync(modelPath)).digest('hex') !== sha) throw Error('Model SHA');
  const { getLlama } = await import(runtime+'/node-llama-cpp/dist/index.js');
  const llama = await getLlama({ gpu, build: 'never' });
  if (llama.gpu !== gpu) throw Error('Wrong device');
  const model = await llama.loadModel({ modelPath });
  const context = await model.createEmbeddingContext({contextSize: 2048});
  return {
    async encode(input) {
      const v = Array.from((await context.getEmbeddingFor(input)).vector);
      if (v.length !== 768 || !v.every(Number.isFinite) || !v.some(Boolean)) throw Error('Bad vector');
      return v;
    },
    close: () => llama.dispose()
  };
}
export const prompt = q => 'task: search result | query: '+q;

if (resolve(process.argv[1]) === import.meta.filename) {
  const batch = process.argv[2] === 'batch';
  if (batch && process.env.SVJ_WORKERS_PAUSED !== 'confirmed') throw Error('Coordinate mbxp first');
  const model = await loadModel(!batch && process.argv[2] === 'cpu' ? false : 'metal');
  if (batch) {
    for await (const line of createInterface({input:process.stdin})) {
      const {hash,input} = JSON.parse(line);
      if (createHash('sha256').update(input).digest('hex') !== hash) throw Error('Passage SHA');
      console.log(JSON.stringify({hash,model:'embeddinggemma-q8:'+sha+':v1',value:await model.encode(input)}));
    }
    await model.close();
  } else {
    process.umask(0o077);
    createServer(async (req,res) => {
      try {
        let q = '';
        req.setEncoding('utf8');
        for await (const block of req) {
          q += block;
          if (q.length > 1000) throw Error();
        }
        res.end(JSON.stringify(await model.encode(prompt(q))));
      } catch { res.writeHead(503).end(); }
    }).listen('/run/svj/embed.sock');
  }
}
