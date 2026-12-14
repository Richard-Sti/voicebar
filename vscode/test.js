// node vscode/test.js — real filesystem, stand-ins for VS Code and both CLIs.
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const { randomUUID } = require('node:crypto')
const wait = require('node:timers/promises').setTimeout
const home = fs.mkdtempSync(path.join(require('node:os').tmpdir(), 'voicebar-'))
const root = path.join(home, 'Library/Application Support/VoiceBar/Edits')
const commands = {}, sent = [], warnings = [], subscriptions = []
const id = randomUUID()
const session = { sessionId: id, pid: 13, kind: 'interactive', status: 'idle', cwd: home }
const terminal = { processId: 12, sendText: text => sent.push(text) }
const document = { uri: { scheme: 'file' }, fileName: path.join(home,'main.tex'), version: 1, getText: () => 'a $b$' }
fs.writeFileSync(document.fileName, document.getText())
const selection = { start: {line:0, character:0}, end: {line:0, character:5}, isEqual: s => s === selection }
const editor = { document, selection, selections: [selection] }
let provider = 0
const window = {
    state: { focused: true }, activeTextEditor: editor, terminals: [terminal],
    showQuickPick: items => items[typeof items[0] === 'string' ? provider : 0],
    showInputBox: () => id, showWarningMessage: msg => warnings.push(msg),
    createOutputChannel: () => ({ info(){}, warn(){} }),
    createStatusBarItem: () => ({ show(){}, hide(){} }), setStatusBarMessage(){}, onDidCloseTerminal(){}
}
function execFile(bin, args, opts, cb) {
    if (!cb) cb = opts
    if (bin.endsWith('/codex')) sent.push(args)
    cb(null, {stdout: bin === '/bin/ps' ? '12 13 13 claude' : JSON.stringify([session])})
}
const mocks = {
    vscode: { window, StatusBarAlignment:{}, commands: { registerCommand: (k,v) => { commands[k] = v } } },
    'node:os': { homedir: () => home }, 'node:child_process': { execFile }
}
const mod = {}
require('node:vm').runInNewContext(fs.readFileSync(path.join(__dirname,'extension.js'),'utf8'),
    { module:mod, require: k => mocks[k] || require(k), setTimeout })
async function until(test) {
    for (let i=0; i<100 && !test(); i++) await wait(25)
    assert.ok(test(), 'timeout')
}
async function request(change = () => {}) {
    const dir = path.join(root, randomUUID())
    fs.mkdirSync(dir)
    await until(() => fs.existsSync(path.join(dir, 'ready')))
    change()
    fs.writeFileSync(path.join(dir,'instruction'), 'shorten $(echo test)')
    return dir
}
async function run() {
    mod.exports.activate({subscriptions, extension: { packageJSON: require('./package.json') }})
    await commands['voicebar.pair']()
    const dir = await request()
    await until(() => sent.length === 2)
    assert.ok(sent[0].endsWith(path.basename(dir) + '/request.txt'))
    assert.ok(!sent[0].includes('echo'))
    assert.equal(sent[1], '\r')
    assert.ok(fs.readFileSync(path.join(dir,'request.txt'),'utf8').includes('a $b$'))
    const sessions = path.join(home, '.claude/sessions')
    fs.mkdirSync(sessions, { recursive: true })
    const record = status => fs.writeFileSync(path.join(sessions, '13.json'), JSON.stringify({ ...session, status }))
    session.status = 'busy'
    record('shell')
    await request()
    await until(() => sent.length === 4)
    record('busy')
    await request()
    await until(() => sent.length === 6)
    record('waiting')
    session.status = 'idle'
    for (const change of [() => editor.selection = {}, () => document.version++,
        () => session.status = 'busy',
        () => { session.status = 'busy'; record('shell'); session.sessionId = randomUUID() }]) {
        const rejected = await request(change)
        await until(() => !fs.existsSync(rejected))
        editor.selection = selection
        session.status = 'idle'
    }
    assert.equal(warnings.length, 4)
    assert.equal(sent.length, 6)
    provider = 1
    await commands['voicebar.pair']()
    await request()
    await until(() => sent.length === 7)
    assert.deepEqual(Array.from(sent[6].slice(0,4)), ['queue','--thread',id,'--message'])
    console.log('VoiceBar pairing and delivery checks passed')
}
run().finally(() => {
    subscriptions.forEach(item => item?.dispose?.())
    fs.rmSync(home, {recursive:true, force:true})
})
