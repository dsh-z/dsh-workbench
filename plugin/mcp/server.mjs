#!/usr/bin/env node
/** dsh-workbench MCP App server（SEP-1865）：零依赖 stdio JSON-RPC 2.0，stdout 仅协议，诊断写 stderr。 */
import { spawn } from 'node:child_process';
import { appendFileSync, existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { readdir, readFile, stat } from 'node:fs/promises';
import http from 'node:http';
import path from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';

const MCP_DIR = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_ROOT = path.resolve(MCP_DIR, '..');
const REPO_ROOT = path.resolve(PLUGIN_ROOT, '..');
const APP_FILE = path.join(MCP_DIR, 'app.html');
const APP_URI = 'ui://dsh-workbench/app.html';
const APP_MIME = 'text/html;profile=mcp-app';
const TITLE = 'DSH 工作台';
const GATEWAY_URL = 'http://127.0.0.1:3425/v1/models';
const PROTOCOLS = new Set(['2024-11-05', '2025-03-26', '2025-06-18']);
const EXEC_TIMEOUT_MS = 12000;
const FALLBACK_HTML = '<!doctype html><meta charset="utf-8"><title>DSH 工作台</title><body style="font:14px system-ui;padding:16px">未找到 app.html，请重新安装插件。</body>';

const cli = (name) => { const prefix = `--${name}=`; const hit = process.argv.slice(2).find((arg) => arg.startsWith(prefix)); return hit ? hit.slice(prefix.length) : ''; };
const DATA_DIR = (() => { const raw = cli('data-dir'); return raw && !raw.includes('${') ? raw : ''; })();
const BOOT_WORK_DIR = cli('work-dir');

class RpcError extends Error { constructor(code, message) { super(message); this.code = code; } }
class ToolError extends Error {}
const isDir = (candidate) => existsSync(candidate) && statSync(candidate).isDirectory();
const truncate = (text, max = 2000) => String(text || '').trim().slice(-max);
const safeName = (value) => String(value || '').replace(/[\\/:*?"<>|\u0000-\u001f]/g, '-').replace(/-{2,}/g, '-').replace(/^[.\s-]+|[.\s-]+$/g, '').slice(0, 80);

function findProjectRoot(start) {
  let current = path.resolve(start);
  while (!existsSync(path.join(current, '.dsh-project'))) { const parent = path.dirname(current); if (parent === current) return path.resolve(start); current = parent; }
  return current;
}

function resolveWorkDir(raw) {
  let candidate = (typeof raw === 'string' && raw.trim()) || BOOT_WORK_DIR;
  if (!candidate && DATA_DIR) { try { candidate = readFileSync(path.join(DATA_DIR, 'recent-workspace.txt'), 'utf8').trim(); } catch { /* 无历史 */ } }
  const absolute = path.resolve(candidate || process.cwd());
  if (!isDir(absolute)) throw new RpcError(-32602, `工作区不存在: ${absolute}`);
  return findProjectRoot(absolute);
}

function rememberWorkDir(workDir) {
  if (DATA_DIR) try { mkdirSync(DATA_DIR, { recursive: true }); writeFileSync(path.join(DATA_DIR, 'recent-workspace.txt'), workDir, 'utf8'); } catch { /* 忽略 */ }
}

const readText = async (file) => { try { return (await readFile(file, 'utf8')).replace(/^\uFEFF/, ''); } catch { return ''; } };

function parseRuns(text) {
  return text.split(/\r?\n/).flatMap((rawLine) => { try { const value = JSON.parse(rawLine.trim()); return value && typeof value === 'object' && !Array.isArray(value) ? [value] : []; } catch { return []; } });
}

function summarize(runs) {
  const streak = new Map(); const recent = [];
  const stats = { totalRuns: 0, success: 0, failed: 0, secondLine: 0, tokens: 0 };
  for (const run of runs) {
    const type = String(run.type || run.event || 'run'); const key = String(run.taskKey || '').trim();
    if (type === 'circuit-reset') { if (key) streak.delete(key.toLowerCase()); continue; }
    if (type !== 'run') continue;
    const code = Number(run.exitCode);
    const tokens = Number(run.tokenTotal ?? ((Number(run.inputTokens) || 0) + (Number(run.outputTokens) || 0) + (Number(run.cacheReadTokens) || 0))) || 0;
    stats.totalRuns += 1; if (code === 0) stats.success += 1; else stats.failed += 1;
    if (run.escalated === true) stats.secondLine += 1; stats.tokens += tokens;
    if (key) {
      const k = key.toLowerCase();
      if (code === 0) streak.delete(k);
      else streak.set(k, { taskKey: key, consecutiveFailures: (streak.get(k)?.consecutiveFailures || 0) + 1, lastTitle: String(run.title || key), lastModel: String(run.model || '') });
    }
    recent.push({ timestamp: String(run.timestamp || ''), taskKey: key, title: String(run.title || key || '未命名任务'), model: String(run.model || ''), exitCode: code, escalated: run.escalated === true, tokenTotal: tokens, durationSec: Number(run.durationSec) || 0 });
  }
  const circuits = [...streak.values()].filter((item) => item.consecutiveFailures >= 2).sort((a, b) => b.consecutiveFailures - a.consecutiveFailures);
  stats.total = stats.totalRuns; stats.successCount = stats.success; stats.secondLineCount = stats.secondLine; stats.tokenTotal = stats.tokens;
  return { stats, circuits, circuitTaskKeys: circuits.map((item) => item.taskKey), recentRuns: recent.slice(-8).reverse() };
}

async function listBriefs(workDir) {
  const directory = path.join(workDir, 'input', 'briefs'); let names = [];
  try { names = (await readdir(directory)).filter((name) => name.toLowerCase().endsWith('.md')); } catch { return { directory, count: 0, items: [] }; }
  const items = (await Promise.all(names.map(async (name) => { try { const info = await stat(path.join(directory, name)); return { name, path: path.join(directory, name), size: info.size, modified: info.mtime.toISOString() }; } catch { return null; } }))).filter(Boolean).sort((a, b) => b.modified.localeCompare(a.modified));
  return { directory, count: items.length, items };
}

async function inspectRepomap(workDir) {
  const file = path.join(workDir, 'output', 'repomap.md'); try { const info = await stat(file); const text = await readText(file); return { exists: true, path: file, size: info.size, lines: text ? text.split(/\r?\n/).length : 0, modified: info.mtime.toISOString() }; } catch { return { exists: false, path: file, size: 0, lines: 0, modified: null }; }
}

function probeGateway() {
  return new Promise((resolve) => {
    const startedAt = Date.now(); let settled = false; let guard = null;
    const finish = (payload) => { if (settled) return; settled = true; if (guard) clearTimeout(guard); resolve({ url: GATEWAY_URL, latencyMs: Date.now() - startedAt, ...payload }); };
    const request = http.get(GATEWAY_URL, { timeout: 1000, headers: { accept: 'application/json' } }, (response) => {
      const chunks = []; response.on('data', (chunk) => { if (chunks.length < 512) chunks.push(chunk); });
      response.on('end', () => {
        let models = [];
        try { const parsed = JSON.parse(Buffer.concat(chunks).toString('utf8')); const data = Array.isArray(parsed) ? parsed : parsed && parsed.data; if (Array.isArray(data)) models = data.map((item) => (item && typeof item === 'object' ? item.id : item)).filter((item) => typeof item === 'string'); } catch { /* 非 JSON */ }
        const statusCode = Number(response.statusCode) || 0; const online = statusCode >= 200 && statusCode < 300;
        finish({ online, reachable: true, statusCode, modelCount: models.length, models: models.slice(0, 50), error: online ? null : `HTTP ${statusCode}` });
      });
      response.on('error', (error) => finish({ online: false, reachable: true, statusCode: 0, modelCount: 0, models: [], error: error.message }));
    });
    request.on('timeout', () => { request.destroy(); finish({ online: false, reachable: false, statusCode: 0, modelCount: 0, models: [], error: 'timeout' }); });
    request.on('error', (error) => finish({ online: false, reachable: false, statusCode: 0, modelCount: 0, models: [], error: error.code || error.message }));
    guard = setTimeout(() => { request.destroy(); finish({ online: false, reachable: false, statusCode: 0, modelCount: 0, models: [], error: 'timeout' }); }, 1150); guard.unref?.();
  });
}

async function buildState(rawWorkDir) {
  const workDir = resolveWorkDir(rawWorkDir); const ledgerPath = path.join(workDir, 'output', 'runs', 'runs.jsonl'); rememberWorkDir(workDir);
  const [anchorText, ledgerText, briefs, repomap, gateway] = await Promise.all([
    readText(path.join(workDir, '.dsh-project')), readText(ledgerPath), listBriefs(workDir), inspectRepomap(workDir), probeGateway()
  ]);
  const firstLine = anchorText.split(/\r?\n/).map((line) => line.trim()).find(Boolean) || ''; const anchorPath = path.join(workDir, '.dsh-project');
  const anchor = { exists: existsSync(anchorPath), path: anchorPath, name: firstLine || path.basename(workDir), firstLine, error: null };
  const runs = parseRuns(ledgerText); const summary = summarize(runs);
  return {
    ok: true, generatedAt: new Date().toISOString(), workDir, projectName: anchor.name, project: anchor.name, anchor,
    stats: summary.stats, summary: { total: summary.stats.totalRuns, success: summary.stats.success, secondLine: summary.stats.secondLine, tokens: summary.stats.tokens }, circuits: summary.circuits, circuitTaskKeys: summary.circuitTaskKeys, ledger: { path: ledgerPath, exists: existsSync(ledgerPath), entryCount: runs.length },
    briefs: briefs.items, briefsCount: briefs.count, briefsDir: briefs.directory, repomap, ledgerPath, gateway, recentRuns: summary.recentRuns, recent: summary.recentRuns
  };
}

function stateText(state) {
  const circuits = state.circuits.length ? state.circuits.map((item) => `${item.taskKey}(${item.consecutiveFailures})`).join('、') : '无';
  const gateway = state.gateway.online ? `在线（${state.gateway.modelCount} 个模型）` : `离线（${state.gateway.error || '不可达'}）`;
  return `工作区: ${state.workDir}\n项目: ${state.projectName}\n派发: ${state.stats.totalRuns} 次 / 成功 ${state.stats.success} / 二线 ${state.stats.secondLine}\nToken: ${state.stats.tokens}\n熔断: ${circuits}\n任务书: ${state.briefsCount} 份\n骨架地图: ${state.repomap.exists ? `${state.repomap.lines} 行` : '未生成'}\n网关: ${gateway}`;
}

const textResult = (payload, text) => ({ content: [{ type: 'text', text: text || JSON.stringify(payload, null, 2) }], structuredContent: payload });

const resolveScript = (fileName) => [path.join(PLUGIN_ROOT, 'skills', 'dsh-workbench', 'scripts', fileName), path.join(REPO_ROOT, 'scripts', fileName)].find((candidate) => existsSync(candidate)) || '';

function runPowerShell(script, scriptArgs, workDir) {
  return new Promise((resolve) => {
    const child = spawn('powershell', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', script, ...scriptArgs], { cwd: workDir, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = ''; let stderr = ''; let done = false; let timer = null;
    const finish = (exitCode, timedOut, spawnError = '') => { if (done) return; done = true; if (timer) clearTimeout(timer); resolve({ exitCode, timedOut, spawnError, stdout, stderr }); };
    child.stdout.setEncoding('utf8'); child.stderr.setEncoding('utf8');
    child.stdout.on('data', (chunk) => { stdout += chunk; }); child.stderr.on('data', (chunk) => { stderr += chunk; });    child.on('error', (error) => finish(-1, false, error.message)); child.on('close', (code) => finish(code ?? -1, false));
    timer = setTimeout(() => { try { child.kill(); } catch { /* 已退出 */ } finish(-1, true, 'timeout'); }, EXEC_TIMEOUT_MS);
  });
}

async function toolOpen(args) {
  const state = await buildState(args.workDir); const result = textResult({ ...state, entrypoint: 'open_dsh_workbench' }, stateText(state));
  result._meta = { ui: { resourceUri: APP_URI } }; return result;
}

async function toolGetState(args) { const state = await buildState(args.workDir); return textResult(state, stateText(state)); }

async function toolBuildRepomap(args) {
  const workDir = resolveWorkDir(args.workDir); const script = resolveScript('build-repomap.ps1');
  if (!script) throw new ToolError('未找到 build-repomap.ps1（插件 skills 与仓库 scripts 均不存在）');
  const startedAt = Date.now(); const run = await runPowerShell(script, ['-WorkDir', workDir], workDir);
  if (run.timedOut) throw new ToolError(`build-repomap.ps1 超过 ${EXEC_TIMEOUT_MS / 1000}s，已终止`);
  if (run.exitCode !== 0) throw new ToolError(`build-repomap.ps1 退出码 ${run.exitCode}: ${truncate(run.stderr || run.stdout)}`);
  const repomap = await inspectRepomap(workDir);
  return textResult({ ok: true, workDir, script, exitCode: run.exitCode, durationMs: Date.now() - startedAt, repomap, output: truncate(run.stdout) }, `骨架地图已刷新: ${repomap.path}（${repomap.lines} 行）`);
}

async function toolNewBrief(args) {
  const workDir = resolveWorkDir(args.workDir); const type = String(args.type || 'task').trim().toLowerCase();
  if (type !== 'task' && type !== 'scout') throw new ToolError('type 只能是 task 或 scout');
  const name = safeName(args.name); if (!name) throw new ToolError('name 不能为空（用于任务书文件名）');
  const goal = typeof args.goal === 'string' ? args.goal : ''; const script = resolveScript('new-brief.ps1');
  if (!script) throw new ToolError('未找到 new-brief.ps1（插件 skills 与仓库 scripts 均不存在）');
  const before = new Set((await listBriefs(workDir)).items.map((item) => item.name)); const startedAt = Date.now();
  const run = await runPowerShell(script, ['-Type', type, '-Name', name, '-Goal', goal], workDir);
  if (run.timedOut) throw new ToolError(`new-brief.ps1 超过 ${EXEC_TIMEOUT_MS / 1000}s，已终止`);
  if (run.exitCode !== 0) throw new ToolError(`new-brief.ps1 退出码 ${run.exitCode}: ${truncate(run.stderr || run.stdout)}`);
  const briefs = await listBriefs(workDir);
  const brief = briefs.items.find((item) => !before.has(item.name)) || briefs.items.find((item) => item.name.includes(name)) || null;
  return textResult({ ok: true, workDir, type, name, goal, script, exitCode: run.exitCode, durationMs: Date.now() - startedAt, brief, briefPath: brief?.path || null, briefExists: Boolean(brief), output: truncate(run.stdout) }, brief ? `任务书已生成: ${brief.path}` : '任务书脚本执行完成（未检测到新增文件）');
}

async function toolResetCircuit(args) {
  const workDir = resolveWorkDir(args.workDir); const taskKey = String(args.taskKey || '').trim();
  if (!taskKey) throw new ToolError('taskKey 不能为空');
  const ledgerPath = path.join(workDir, 'output', 'runs', 'runs.jsonl'); mkdirSync(path.dirname(ledgerPath), { recursive: true });
  const record = { timestamp: new Date().toISOString(), type: 'circuit-reset', event: 'circuit-reset', taskKey, title: `熔断重置: ${taskKey}`, exitCode: 0, durationSec: 0, tokenTotal: 0 };
  const existing = existsSync(ledgerPath) ? readFileSync(ledgerPath, 'utf8') : '';
  appendFileSync(ledgerPath, `${existing && !existing.endsWith('\n') ? '\n' : ''}${JSON.stringify(record)}\n`, 'utf8');
  const result = summarize(parseRuns(await readText(ledgerPath)));
  return textResult({ ok: true, workDir, ledgerPath, record, remainingCircuits: result.circuits, circuitTaskKeys: result.circuitTaskKeys }, `已向账本追加 circuit-reset 并清零 ${taskKey} 的连败计数`);
}

const WD = { type: 'string', description: '目标工作区绝对路径；省略时使用最近工作区或当前目录。' };
const APP_META = { ui: { visibility: ['app'] } };
const ENTRY_META = { ui: { resourceUri: APP_URI }, 'com.google.antigravity/ui': { entrypoints: [{ type: 'aux_pane', title: TITLE }, { type: 'global', title: TITLE }] } };
const TOOLS = [
  { name: 'open_dsh_workbench', title: TITLE, description: '打开 DSH 工作台：查看项目锚点、派发统计、熔断预警、任务书、骨架地图与本地网关状态。所有参数均可省略。', inputSchema: { type: 'object', properties: { workDir: WD }, additionalProperties: false }, _meta: ENTRY_META },
  { name: 'wb_get_state', title: '读取工作台状态', description: '读取 .dsh-project、汇总 runs.jsonl（总次数/成功/二线/Token）与连败 ≥2 的熔断 taskKey，列出 input/briefs/*.md，检查 output/repomap.md 并探测本地网关。', inputSchema: { type: 'object', properties: { workDir: WD }, additionalProperties: false }, _meta: APP_META },
  { name: 'wb_build_repomap', title: '刷新骨架地图', description: '调用 build-repomap.ps1 -WorkDir {dir} 刷新 output/repomap.md。', inputSchema: { type: 'object', properties: { workDir: WD }, additionalProperties: false }, _meta: APP_META },
  { name: 'wb_new_brief', title: '生成四段式任务书', description: '在工作区调用 new-brief.ps1 -Type task|scout -Name {name} -Goal {goal} 生成任务书。', inputSchema: { type: 'object', properties: { workDir: WD, type: { type: 'string', enum: ['task', 'scout'], description: '任务书类型，默认 task。' }, name: { type: 'string', minLength: 1, description: '任务短标识，用于文件名。' }, goal: { type: 'string', description: '写入「任务目标」章节的目标描述。' } }, required: ['name'], additionalProperties: false }, _meta: APP_META },
  { name: 'wb_reset_circuit', title: '解除熔断', description: '向 output/runs/runs.jsonl 追加 circuit-reset 行，清零指定 taskKey 的连续失败计数。', inputSchema: { type: 'object', properties: { workDir: WD, taskKey: { type: 'string', minLength: 1, description: '需要解除熔断的任务键。' } }, required: ['taskKey'], additionalProperties: false }, _meta: APP_META }
];
const RESOURCE = { uri: APP_URI, name: 'DSH 工作台 App', description: 'dsh-workbench 侧边栏单页应用', mimeType: APP_MIME, _meta: { ui: { prefersBorder: false } } };

async function callTool(name, args) {
  try {
    if (name === 'open_dsh_workbench') return await toolOpen(args);
    if (name === 'wb_get_state') return await toolGetState(args);
    if (name === 'wb_build_repomap') return await toolBuildRepomap(args);
    if (name === 'wb_new_brief') return await toolNewBrief(args);
    if (name === 'wb_reset_circuit') return await toolResetCircuit(args);
    throw new RpcError(-32602, `未知工具: ${name || '(空)'}`);
  } catch (error) {
    if (error instanceof RpcError) throw error;
    return { content: [{ type: 'text', text: `[FAIL] ${error.message || error}` }], isError: true };
  }
}

async function dispatch(method, params) {
  switch (method) {
    case 'initialize':
      return { protocolVersion: PROTOCOLS.has(params.protocolVersion) ? params.protocolVersion : '2025-06-18', capabilities: { resources: { listChanged: false }, tools: { listChanged: false } }, serverInfo: { name: 'dsh-workbench', version: '1.0.0', title: TITLE }, instructions: '使用 open_dsh_workbench 打开 DSH 工作台。' };
    case 'ping': return {};
    case 'resources/list': return { resources: [RESOURCE] };
    case 'resources/read':
      if (params.uri !== APP_URI) throw new RpcError(-32602, `未知资源: ${params.uri || '(空)'}`);
      return { contents: [{ uri: APP_URI, mimeType: APP_MIME, text: await readText(APP_FILE) || FALLBACK_HTML, _meta: { ui: { prefersBorder: false } } }] };
    case 'tools/list': return { tools: TOOLS };
    case 'tools/call': return await callTool(typeof params.name === 'string' ? params.name : '', params.arguments && typeof params.arguments === 'object' && !Array.isArray(params.arguments) ? params.arguments : {});
    default:
      if (method.startsWith('notifications/')) return undefined;
      throw new RpcError(-32601, `不支持的方法: ${method || '(空)'}`);
  }
}

const send = (payload) => process.stdout.write(`${JSON.stringify(payload)}\n`);
const errorPayload = (id, code, message) => ({ jsonrpc: '2.0', id: id ?? null, error: { code, message } });

async function handleLine(line) {
  const trimmed = line.trim();
  if (!trimmed) return;
  let message;
  try { message = JSON.parse(trimmed); } catch { send(errorPayload(null, -32700, 'Parse error')); return; }
  if (!message || typeof message !== 'object' || Array.isArray(message)) { send(errorPayload(null, -32600, 'Invalid Request')); return; }
  const notification = message.id === undefined || message.id === null;
  try {
    const result = await dispatch(String(message.method || ''), message.params && typeof message.params === 'object' ? message.params : {});
    if (!notification && result !== undefined) send({ jsonrpc: '2.0', id: message.id, result });
  } catch (error) {
    if (!notification) send(errorPayload(message.id, error.code || -32603, error.message || String(error)));
    process.stderr.write(`[dsh-workbench-mcp] ${error && error.stack ? error.stack : error}\n`);
  }
}

const input = createInterface({ input: process.stdin, crlfDelay: Infinity, terminal: false });
let queue = Promise.resolve();
input.on('line', (line) => { queue = queue.then(() => handleLine(line)).catch((error) => process.stderr.write(`[dsh-workbench-mcp] line handler error: ${error && error.stack ? error.stack : error}\n`)); });
input.on('close', () => { queue.finally(() => process.exit(0)); });
process.stdout.on('error', () => process.exit(0));
process.on('SIGINT', () => process.exit(0));
process.on('SIGTERM', () => process.exit(0));
process.stderr.write(`[dsh-workbench-mcp] ready (plugin: ${PLUGIN_ROOT})\n`);
