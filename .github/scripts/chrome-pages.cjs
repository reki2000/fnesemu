// Inspect only the browser in the hung test's process group.
const {execFileSync} = require('node:child_process');
const {readFileSync} = require('node:fs');

function debugPort(group) {
  const processes = execFileSync('ps', ['-ww', '-ax', '-o', 'pgid=,command='], {encoding: 'utf8'});
  for (const line of processes.split('\n')) {
    const [pid, ...args] = line.trim().split(/\s+/);
    if (pid !== group || args.some(arg => arg.startsWith('--type='))) continue;
    const port = args.find(arg => arg.startsWith('--remote-debugging-port='))?.split('=')[1];
    if (!port) continue;
    if (port !== '0') return Number(port);
    const profile = args.find(arg => arg.startsWith('--user-data-dir='))?.slice('--user-data-dir='.length);
    if (profile) return Number(readFileSync(profile + '/DevToolsActivePort', 'utf8').split('\n')[0]);
  }
}

function inspectPage(page, origin) {
  const socket = new WebSocket(origin.replace('http:', 'ws:') + new URL(page.webSocketDebuggerUrl).pathname);
  socket.onopen = () => {
    socket.send(JSON.stringify({id: 2, method: 'Runtime.enable'}));
    socket.send(JSON.stringify({
    id: 1, method: 'Runtime.evaluate',
    params: {expression: `Array.from(document.querySelectorAll('iframe'), frame => {
      const w = frame.contentWindow;
      return {
        url: w.location.pathname,
        state: w.document.readyState,
        text: w.document.body?.innerText.slice(0, 300),
        resources: w.performance.getEntriesByType('resource').map(r =>
          [new URL(r.name).pathname, r.responseStatus, r.decodedBodySize])
      };
    })`, returnByValue: true},
    }));
  };
  socket.onmessage = event => {
    const reply = JSON.parse(event.data);
    if (reply.method === 'Runtime.exceptionThrown') {
      const details = reply.params.exceptionDetails;
      console.log('Exception', details.exception?.description ?? details.text);
    }
    if (reply.method === 'Runtime.consoleAPICalled' && ['warning','error'].includes(reply.params.type)) {
      console.log('Console error', reply.params.args.map(a => a.description ?? a.value));
    }
    if (reply.id !== 1) return;
    console.log('Test frames', JSON.stringify(reply.result?.result?.value ?? reply));
    socket.close();
  };
  socket.onerror = () => console.warn('Chrome DevTools connection failed', page.id);
}

async function main() {
  const port = debugPort(process.argv[2]);
  if (!port) throw new Error('No Chrome debugging port in the test process group');
  const origin = 'http://127.0.0.1:' + port;
  const response = await fetch(origin + '/json/list', {redirect: 'error'});
  if (!response.ok) throw new Error('DevTools HTTP ' + response.status);
  const targets = await response.json();
  console.log('Chrome targets', targets.length);
  for (const {id, type, url, title} of targets) {
    console.log('Chrome target', JSON.stringify({id, type, url, title}));
  }
  for (const target of targets) {
    if (target.type === 'page' && target.webSocketDebuggerUrl) inspectPage(target, origin);
  }
}

main().catch(error => {
  console.warn('Chrome diagnostics:', error.message);
  process.exitCode = 1;
});
