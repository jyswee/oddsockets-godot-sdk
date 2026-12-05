// JS-SDK player for the cross-SDK part of tests/peer_link_regression.gd (run with NODE_PATH holding
// @oddsockets/js and @roamhq/wrtc installs). PEER_PREFIX=godot- for the Godot test. env: OS_KEY, CH (channel), ME (this player's userId).
// Opens a link to the Unity player (unity-<ME>) as soon as it is in the channel, echoes both lanes
// as "echo:<text>", sends one JSON message, prints what it saw, exits when Unity says bye-now or after 4 min.
const OddSockets = require('@oddsockets/js');
const wrtc = require('@roamhq/wrtc');
const { OS_KEY: KEY, CH, ME } = process.env;
const MANAGER = process.env.ODDSOCKETS_MANAGER_URL;
const UNITY = (process.env.PEER_PREFIX || 'unity-') + ME;
const dec = new TextDecoder();
(async () => {
  const c = new OddSockets({ apiKey: KEY, userId: ME, managerUrl: MANAGER, autoConnect: false, peer: { RTCPeerConnection: wrtc.RTCPeerConnection } });
  c.on('error', () => {});
  await c.connect();
  const chan = c.channel(CH);
  await chan.subscribe(() => {});
  console.log('partner ready on', c.getWorkerInfo().workerId);
  const stats = { rel: 0, unrel: 0, paths: [], errors: [] };
  let link = null; let sentJson = false;
  const wire = (l) => {
    l.on('path', (p) => {
      stats.paths.push(p);
      if (p === 'direct' && !sentJson) { sentJson = true; l.sendReliable({ hello: 'from-js' }); }
    });
    l.on('error', (e) => stats.errors.push(e.message));
    l.on('message', (d, info) => {
      const text = d instanceof Uint8Array ? dec.decode(d) : JSON.stringify(d);
      if (text === 'bye-now') { finish(); return; }
      if (info.reliable) { stats.rel++; l.sendReliable(new TextEncoder().encode('echo:' + text)); }
      else { stats.unrel++; l.sendUnreliable(new TextEncoder().encode('echo:' + text)); }
    });
    return l;
  };
  chan.on('peer', (l) => { if (!link) link = wire(l); });
  // open as soon as the Unity player is in the channel (both sides open)
  const t = setInterval(async () => {
    if (link) return clearInterval(t);
    const p = await chan.getPresence().catch(() => null);
    if (p && (p.occupants || []).some((o) => o.userId === UNITY) && !link) link = wire(chan.peer(UNITY));
  }, 300);
  const finish = () => {
    console.log('partner saw', JSON.stringify(stats), 'last path', link && link.path);
    setTimeout(() => { c.disconnect(); process.exit(stats.errors.length ? 1 : 0); }, 500);
  };
  setTimeout(finish, 240000);
})().catch((e) => { console.error('partner FAILED', e.message); process.exit(1); });
