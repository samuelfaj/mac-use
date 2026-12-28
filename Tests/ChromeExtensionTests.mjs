import assert from 'node:assert/strict';
import {test} from 'node:test';

function makeEvent() {
  const listeners = [];
  return {
    addListener(listener) { listeners.push(listener); },
    fire(...args) { for (const listener of listeners) listener(...args); },
  };
}

let activeTabId;
let nextTabId = 7;
let activatedDuringCreation = false;
let activateOnScript = false;
let currentTabId;
let getGate;
const tabs = new Map([[1, {id: 1, active: true, status: 'complete', url: 'https://user.example/'}]]);
const removedTabIds = [];
const activated = makeEvent();
const removed = makeEvent();
const installed = makeEvent();
const updated = makeEvent();
let connection;
const noopEvent = makeEvent();
const clicked = makeEvent();
const alarm = makeEvent();
let connectCount = 0;
const groupCalls = [];
const groupUpdateCalls = [];
let groupQueryResult = [];
let groupThrow = false;
let nextGroupId = 100;
const debuggerCalls = [];
const debuggerEvent = makeEvent();
const debuggerDetached = makeEvent();
let dialogOnClick = false;
const attachedTabs = new Set();

globalThis.chrome = {
  debugger: {
    onEvent: debuggerEvent, onDetach: debuggerDetached,
    async attach(source, version) { assert.equal(version, '1.3'); attachedTabs.add(source.tabId); },
    async detach(source) { attachedTabs.delete(source.tabId); debuggerDetached.fire(source); },
    async sendCommand(source, method, params) {
      debuggerCalls.push({tabId: source.tabId, method, params});
      if (method === 'Runtime.enable') debuggerEvent.fire(source, 'Runtime.executionContextCreated', {context: {id: 3, origin: 'chrome-extension://test-extension'}});
      if (dialogOnClick && method === 'Input.dispatchMouseEvent' && params.type === 'mouseReleased') {
        debuggerEvent.fire(source, 'Page.javascriptDialogOpening', {type: 'prompt', message: 'Name?', defaultPrompt: ''});
      }
      if (method === 'Page.handleJavaScriptDialog') debuggerEvent.fire(source, 'Page.javascriptDialogClosed', {});
      if (method === 'Page.getFrameTree') return {frameTree: {frame: {id: 'frame'}}};
      if (method === 'Page.createIsolatedWorld') return {executionContextId: 3};
      if (method === 'Runtime.evaluate') {
        if (params.expression.startsWith('(function pageOperation')) return {result: {value: {url: tabs.get(source.tabId).url, elements: []}}};
        if (params.expression.startsWith('(function settlePoll')) return {result: {value: {pending: 0, idle: 1000}}};
        return {result: {objectId: 'file-object', value: 42}};
      }
      if (method === 'DOM.describeNode') return {node: {nodeName: 'INPUT', attributes: ['type', 'file'], backendNodeId: 19}};
      return {};
    },
  },
  downloads: {
    async download(options) { assert.ok(!options.filename.startsWith('/')); return 21; },
    async search({id}) { return [{id, state: 'complete', filename: '/tmp/Downloads/mac-use/test'}]; },
  },
  runtime: {
    id: 'test-extension',
    lastError: undefined,
    onInstalled: installed,
    onStartup: noopEvent,
    connectNative() {
      connectCount++;
      connection = {onMessage: makeEvent(), onDisconnect: makeEvent(), postMessage() {}, disconnect() { this.onDisconnect.fire(); }};
      return connection;
    },
  },
  alarms: {create() {}, onAlarm: alarm},
  action: {onClicked: clicked, setBadgeText() {}, setTitle() {}},
  tabs: {
    onActivated: activated,
    onRemoved: removed,
    onUpdated: updated,
    async group({groupId, tabIds, createProperties}) {
      if (groupThrow) throw new Error('group failed');
      groupCalls.push({groupId, tabIds, createProperties});
      if (groupId !== undefined) return groupId;
      return nextGroupId++;
    },
    async create({active: requestedActive, url}) {
      assert.equal(requestedActive, false);
      const tab = {id: nextTabId++, active: false, status: 'complete', url, windowId: 1};
      currentTabId = tab.id;
      tabs.set(tab.id, tab);
      if (activatedDuringCreation) activated.fire({tabId: tab.id});
      return {...tab};
    },
    async get(id) {
      if (getGate) {
        const gate = getGate;
        getGate = undefined;
        gate.started();
        await gate.wait;
      }
      const tab = tabs.get(id);
      if (!tab) throw new Error('No tab with id');
      return {...tab, active: activeTabId === id};
    },
    async update(id, changes) { Object.assign(tabs.get(id), changes); return tabs.get(id); },
    async remove(id) {
      if (!tabs.has(id)) throw new Error('No tab with id');
      removedTabIds.push(id);
      tabs.delete(id);
      if (activeTabId === id) activeTabId = undefined;
      removed.fire(id);
    },
  },
  windows: {async getLastFocused() { return {id: 1, incognito: false}; }},
  tabGroups: {
    async query({windowId, title}) {
      assert.equal(title, 'mac-use');
      return groupQueryResult.filter(g => windowId === undefined || g.windowId === windowId);
    },
    async update(groupId, changes) { groupUpdateCalls.push({groupId, changes}); return {id: groupId, ...changes}; },
  },
  scripting: {async executeScript({func, args = []}) {
    if (/__macUseInput\b/.test(func.toString())) return [{result: 1}];
    if (func.name === 'pageQuery') return [{result: args[0].action === 'get_text' ? 'page text' : [{tag: 'a', attributes: {href: '/next'}}]}];
    if (func.name === 'resolveTarget') return [{result: {x: args[0].x ?? 10, y: args[0].y ?? 20, href: 'https://example.com/file'}}];
    if (activateOnScript) activated.fire({tabId: currentTabId});
    return [{result: {url: tabs.get(currentTabId).url, elements: []}}];
  }},
};

const {handleRequest, runRequest, pageOperation, resolveTarget, settleBegin, settlePoll, pendingRequests, settle, siteOf, loaded, bounded, extensionVersion} = await import('../chrome-extension/background.js');

const controls = args => pageOperation('browser_snapshot', {elements: true, ...args}).elements;

test('browser_act rejects a reused element whose label changes after its snapshot', () => {
  let clicks = 0;
  const button = fakeElement('BUTTON', {innerText: 'Save', click() { clicks++; }});
  withPage([button], {}, () => {
    const [{ref}] = controls();
    button.innerText = 'Delete';
    // The refusal says what the control is now, so the caller can tell whether it is still the one it means.
    assert.throws(() => pageOperation('browser_act', {action: 'click', ref}), /stale_reference: .* is now button "Delete"/);
    assert.equal(clicks, 0);
    button.innerText = 'Save';
    const [again] = controls();
    button.getBoundingClientRect = () => ({width: 0, height: 0});
    assert.throws(() => pageOperation('browser_act', {action: 'click', ref: again.ref}), /stale_reference: .* no longer visible/);
    assert.equal(clicks, 0);
  });
});

test('a page that reports visible can still be read', () => {
  // Focus emulation makes the owned background tab report "visible", so the page cannot be the
  // one to decide whether the user is looking; the service worker checks tab selection instead.
  withPage([textNode('page text')], {}, () => {
    globalThis.document.visibilityState = 'visible';
    assert.equal(pageOperation('browser_snapshot', {}).rows, 'page text');
  });
});

async function openSession(id) {
  const session = `00000000-0000-0000-0000-${String(id).padStart(12, '0')}`;
  await handleRequest({operation: 'browser_open', session, arguments: {url: 'https://example.com/'}});
  return {session, tabId: currentTabId};
}

test('browser_close removes an owned tab that is still inactive', async () => {
  const {session, tabId} = await openSession(1);
  assert.deepEqual(await handleRequest({operation: 'browser_close', session}), {closed: true, released: true});
  assert.deepEqual(removedTabIds, [tabId]);
  assert.equal(tabs.has(1), true);
});

test('browser_close leaves a tab selected by the user open', async () => {
  const {session, tabId} = await openSession(2);
  activeTabId = tabId;
  activated.fire({tabId});
  assert.deepEqual(await handleRequest({operation: 'browser_close', session}), {closed: false, released: true});
  assert.equal(tabs.has(tabId), true);
  activeTabId = undefined;
});

test('activation during tab creation transfers ownership to the user', async () => {
  activatedDuringCreation = true;
  const {session, tabId} = await openSession(3);
  activatedDuringCreation = false;
  assert.deepEqual(await handleRequest({operation: 'browser_close', session}), {closed: false, released: true});
  assert.equal(tabs.has(tabId), true);
});

test('selection during the activity lookup preserves the tab after it becomes inactive', async () => {
  const {session, tabId} = await openSession(8);
  let startLookup;
  let finishLookup;
  const lookupStarted = new Promise(resolve => { startLookup = resolve; });
  const lookupGate = new Promise(resolve => { finishLookup = resolve; });
  getGate = {started: startLookup, wait: lookupGate};
  const closing = handleRequest({operation: 'browser_close', session});
  await lookupStarted;
  activeTabId = tabId;
  activated.fire({tabId});
  activeTabId = undefined;
  finishLookup();
  assert.deepEqual(await closing, {closed: false, released: true});
  assert.equal(tabs.has(tabId), true);
});

test('browser_close releases a session if its tab was already removed', async () => {
  const {session, tabId} = await openSession(4);
  await chrome.tabs.remove(tabId);
  assert.deepEqual(await handleRequest({operation: 'browser_close', session}), {closed: false, released: false});
  assert.equal(removedTabIds.filter(id => id === tabId).length, 1);
});

test('disconnect best-effort closes owned inactive tabs and leaves selected tabs open', async () => {
  const unattended = await openSession(5);
  const selected = await openSession(6);
  activeTabId = selected.tabId;
  activated.fire({tabId: selected.tabId});
  installed.fire();
  connection.onDisconnect.fire();
  await new Promise(resolve => setTimeout(resolve, 0));
  assert.equal(tabs.has(unattended.tabId), false);
  assert.equal(tabs.has(selected.tabId), true);
  activeTabId = undefined;
});

test('browser_snapshot waits for a loading tab instead of failing', async () => {
  const {session, tabId} = await openSession(70);
  const get = chrome.tabs.get;
  let gets = 0;
  chrome.tabs.get = async id => {
    const tab = await get.call(chrome.tabs, id);
    if (id === tabId && gets++ < 2) return {...tab, status: 'loading'};
    return {...tab, status: 'complete'};
  };
  try {
    assert.deepEqual(await handleRequest({operation: 'browser_snapshot', session}), {url: 'https://example.com/', elements: []});
    assert.ok(gets >= 3);
  } finally {
    chrome.tabs.get = get;
  }
});

test('opening a page that goes on loading waits for its content once, not again before reading it', async () => {
  const original = chrome.scripting.executeScript;
  let asked = 0;
  chrome.scripting.executeScript = async options => {
    if (options.func.name !== 'loadPoll') return original(options);
    asked++;
    return [{result: {idle: 0, text: 5000, read: true}}];
  };
  updated.fire(0, {});
  const create = chrome.tabs.create;
  chrome.tabs.create = async options => { const tab = await create(options); tabs.get(tab.id).status = 'loading'; return tab; };
  try {
    const session = '00000000-0000-4000-8000-000000000071';
    assert.equal((await handleRequest({operation: 'browser_open', session, arguments: {url: 'https://example.com/'}})).url, 'https://example.com/');
    assert.equal(asked, 1);
    await handleRequest({operation: 'browser_close', session});
  } finally {
    chrome.scripting.executeScript = original;
    chrome.tabs.create = create;
  }
});

test('activation while a snapshot is in flight prevents the result from being returned', async () => {
  const {session} = await openSession(7);
  activateOnScript = true;
  await assert.rejects(handleRequest({operation: 'browser_snapshot', session}), /human_activity/);
  activateOnScript = false;
  await handleRequest({operation: 'browser_close', session});
});

test('browser_open groups tabs in a collapsed mac-use group', async () => {
  groupQueryResult = [];
  groupCalls.length = 0;
  groupUpdateCalls.length = 0;
  const first = await openSession(11);
  assert.equal(groupUpdateCalls.length, 1);
  assert.deepEqual(groupUpdateCalls[0].changes, {title: 'mac-use', color: 'grey', collapsed: true});
  const groupId = groupUpdateCalls[0].groupId;
  groupQueryResult = [{id: groupId, windowId: 1, title: 'mac-use'}];
  const collapsedUpdates = groupUpdateCalls.length;
  const second = await openSession(12);
  assert.equal(groupCalls[groupCalls.length - 1].groupId, groupId);
  assert.deepEqual(groupCalls[groupCalls.length - 1].tabIds, [second.tabId]);
  assert.equal(groupUpdateCalls.length, collapsedUpdates);
  await handleRequest({operation: 'browser_close', session: first.session});
  await handleRequest({operation: 'browser_close', session: second.session});
  groupQueryResult = [];
});

test('moving a tab out of the group transfers ownership to the user', async () => {
  groupQueryResult = [];
  const {session, tabId} = await openSession(13);
  updated.fire(tabId, {groupId: -1});
  await assert.rejects(handleRequest({operation: 'browser_snapshot', session}), /human_activity/);
  await handleRequest({operation: 'browser_close', session});
  groupQueryResult = [];
});

test('grouping failure still lets browser_open succeed', async () => {
  groupThrow = true;
  const {session} = await openSession(14);
  groupThrow = false;
  await handleRequest({operation: 'browser_snapshot', session});
  await handleRequest({operation: 'browser_close', session});
});

test('alarm reconnects after a drop and clicking while connected keeps the connection', () => {
  connection.onDisconnect.fire();
  const dropped = connection;
  const before = connectCount;
  alarm.fire({name: 'other'});
  assert.equal(connectCount, before);
  alarm.fire({name: 'keep-connected'});
  assert.equal(connectCount, before + 1);
  assert.notEqual(connection, dropped);
  let disconnects = 0;
  connection.disconnect = () => { disconnects++; };
  clicked.fire();
  alarm.fire({name: 'keep-connected'});
  assert.equal(disconnects, 0);
  assert.equal(connectCount, before + 1);
});

function withPage(elements, {top = () => undefined, innerHeight = 800} = {}, run) {
  const previous = {document: globalThis.document, getComputedStyle: globalThis.getComputedStyle, location: globalThis.location,
    snapshot: globalThis.__macUseSnapshot, page: globalThis.__macUsePage, innerHeight: globalThis.innerHeight, innerWidth: globalThis.innerWidth,
    HTMLSelectElement: globalThis.HTMLSelectElement};
  try {
    delete globalThis.__macUseSnapshot;
    delete globalThis.__macUsePage;
    globalThis.document = {
      visibilityState: 'hidden', readyState: 'complete', title: 'test',
      body: fakeElement('BODY', {childNodes: elements, matches: () => false}),
      elementFromPoint(x, y) { return top(x, y); },
    };
    globalThis.getComputedStyle = element => ({visibility: 'visible', display: 'block', opacity: '1', cursor: 'auto', ...element.style});
    globalThis.location = {href: 'https://example.test/'};
    globalThis.innerHeight = innerHeight;
    globalThis.innerWidth = 1000;
    return run();
  } finally {
    for (const [key, value] of Object.entries({document: previous.document, getComputedStyle: previous.getComputedStyle,
      location: previous.location, __macUseSnapshot: previous.snapshot, __macUsePage: previous.page, innerHeight: previous.innerHeight,
      innerWidth: previous.innerWidth, HTMLSelectElement: previous.HTMLSelectElement})) {
      if (value === undefined) delete globalThis[key];
      else globalThis[key] = value;
    }
  }
}

const textNode = data => ({nodeType: 3, data});

function fakeElement(tagName, extra = {}) {
  const attributes = new Map(Object.entries(extra.attributes ?? {}));
  const element = {
    nodeType: 1, childNodes: [], tabIndex: -1, matches: () => true,
    tagName, type: '', disabled: false, readOnly: false, value: '', innerText: '', labels: [], isConnected: true,
    getAttribute(name) { return attributes.get(name) ?? null; },
    hasAttribute(name) { return attributes.has(name); },
    contains(other) { return other === this; },
    getBoundingClientRect: () => ({left: 10, top: 10, right: 110, bottom: 30, width: 100, height: 20}),
    getRootNode() { return {}; },
    focus() {},
    scrollIntoView() {},
    dispatchEvent(event) { (this.events ??= []).push(event.type); },
    ...extra,
  };
  delete element.attributes;
  return element;
}

function fakeSelect(optionList, selectedIndex = 0) {
  const select = fakeElement('SELECT');
  select.options = optionList.map(([value, text, disabled = false], index) => ({value, text, disabled, index}));
  select.selectedIndex = selectedIndex;
  Object.defineProperty(select, 'value', {get() { return this.options[this.selectedIndex]?.value ?? ''; }, configurable: true});
  return select;
}

test('snapshot lists select options up to what one question takes, with the selected value', () => {
  // Capped at 50, a list of countries ended before Paraguay.
  const select = fakeSelect(Array.from({length: 300}, (_, i) => [`v${i}`, ` Option ${i} `]), 2);
  withPage([select], {}, () => {
    const [item] = controls();
    assert.equal(item.options.length, 250);
    assert.deepEqual(item.options[1], {text: 'Option 1'});
    assert.equal(item.value, 'Option 2');
  });
});

test('snapshot marks covered elements and acting on them fails', () => {
  let clicks = 0;
  const button = fakeElement('BUTTON', {click() { clicks++; }});
  const overlay = fakeElement('DIV');
  let covering = overlay;
  withPage([button], {top: () => covering}, () => {
    const [item] = controls();
    assert.equal(item.covered, true);
    assert.throws(() => pageOperation('browser_act', {action: 'click', ref: item.ref}), /element is covered/);
    assert.equal(clicks, 0);
    covering = button;
    const [free] = controls();
    assert.equal(free.covered, undefined);
    pageOperation('browser_act', {action: 'click', ref: free.ref});
    assert.equal(clicks, 1);
    // A bar fixed to the top lies over whatever is scrolled under it; that is no reason to give up on a field.
    covering = overlay;
    button.scrollIntoView = () => { covering = button; };
    pageOperation('browser_act', {action: 'click', ref: free.ref});
    assert.equal(clicks, 2);
  });
});

test('snapshot keeps off-screen live regions and flags them', () => {
  const offscreen = {left: 0, top: 5000, right: 100, bottom: 5020, width: 100, height: 20};
  const status = fakeElement('DIV', {attributes: {role: 'status'}, innerText: 'Saved', getBoundingClientRect: () => offscreen});
  const polite = fakeElement('SPAN', {attributes: {'aria-live': 'polite'}, innerText: '3 results', getBoundingClientRect: () => offscreen});
  const alert = fakeElement('DIV', {attributes: {role: 'alert'}});
  withPage([status, polite, alert], {}, () => {
    const items = controls();
    assert.equal(items.length, 3);
    assert.equal(items[0].offscreen, true);
    assert.equal(items[1].offscreen, true);
    assert.equal(items[2].offscreen, undefined);
  });
});

test('fill on a select picks an option by value or text and dispatches input and change', () => {
  const select = fakeSelect([['a', 'Alpha'], ['b', 'Beta'], ['c', 'Gamma', true]]);
  withPage([select], {}, () => {
    let ref = controls()[0].ref;
    pageOperation('browser_act', {action: 'fill', ref, text: 'b'});
    assert.equal(select.value, 'b');
    assert.deepEqual(select.events, ['input', 'change']);
    ref = controls()[0].ref;
    pageOperation('browser_act', {action: 'fill', ref, text: 'Alpha'});
    assert.equal(select.value, 'a');
  });
  // A table for four was booked for five: the values counted from 0, and "4" was looked for among them first.
  const guests = fakeSelect([['x', 'Choose'], ['0', '1'], ['1', '2'], ['2', '3'], ['3', '4'], ['4', '5']]);
  withPage([guests], {}, () => {
    pageOperation('browser_act', {action: 'fill', ref: controls()[0].ref, text: '4'});
    assert.equal(guests.options[guests.selectedIndex].text, '4');
  });
  // What is listed of an option can be handed back as it is, however the page wrote it.
  const long = `Express ${'delivery '.repeat(30)}`;
  const shipping = fakeSelect([['p', 'Post'], ['e', `Express\n   ${'delivery '.repeat(30)}`]]);
  withPage([shipping], {}, () => {
    const [{ref, options}] = controls();
    assert.ok(options[1].text.length === 200 && long.startsWith(options[1].text));
    pageOperation('browser_act', {action: 'fill', ref, text: options[1].text});
    assert.equal(shipping.value, 'e');
  });
});

test('fill on a select fails without changing it when no option matches', () => {
  const select = fakeSelect([['a', 'Alpha'], ['c', 'Gamma', true]]);
  withPage([select], {}, () => {
    for (const text of ['missing', 'c']) {
      const ref = controls()[0].ref;
      assert.throws(() => pageOperation('browser_act', {action: 'fill', ref, text}), /No enabled option matches/);
    }
    assert.equal(select.value, 'a');
    assert.equal(select.events, undefined);
  });
});

test('an action waits for the requests it caused and for nothing older', async () => {
  // A chat page always has a poll open. Counting it would hold every action for seconds, and missing
  // the request a click sends returned the page before its answer was on it.
  const open = new Map([['poll', {sent: 100}], ['answer', {sent: 205}], ['stream', {sent: 210, answered: 300}]]);
  assert.equal(pendingRequests(open, 200, 400), 2);
  assert.equal(pendingRequests(open, 200, 1400), 1, 'an answer that keeps streaming is not waited for');
  assert.equal(pendingRequests(undefined, 200), 0);

  const {session, tabId} = await openSession(20);
  const mark = Date.now();
  const report = (method, params) => debuggerEvent.fire({tabId}, method, params);
  report('Network.requestWillBeSent', {requestId: 'image', type: 'Image'});
  report('Network.requestWillBeSent', {requestId: 'data', type: 'Fetch'});
  const limits = {pollMs: 5, quietMs: 10, idleCapMs: 2000, stillMs: 2000, pendingCapMs: 2000, mark};
  let done = false;
  // Every page opened after one with a slow script took four seconds: its request was never reported as ended.
  report('Network.requestWillBeSent', {requestId: 'left behind', type: 'Script', loaderId: 'previous'});
  report('Page.frameNavigated', {frame: {id: 'ad', parentId: 'main', loaderId: 'other'}});
  report('Network.requestWillBeSent', {requestId: 'data', type: 'Fetch', loaderId: 'current'});
  report('Page.frameNavigated', {frame: {id: 'main', loaderId: 'current'}});
  const settling = settle(session, limits).then(result => { done = true; return result; });
  await new Promise(resolve => setTimeout(resolve, 40));
  assert.equal(done, false, 'the request the action sent is still open');
  report('Network.loadingFinished', {requestId: 'data'});
  assert.equal((await settling).settled, true, 'an image does not decide whether the page can be read');
  await handleRequest({operation: 'browser_close', session});
});

test('the page is watched for changes from the moment before the action', async () => {
  const previous = {MutationObserver: globalThis.MutationObserver, document: globalThis.document, watch: globalThis.__macUseWatch};
  let mutate;
  globalThis.MutationObserver = class { constructor(callback) { mutate = callback; } observe() {} disconnect() {} };
  const listeners = {};
  globalThis.document = {addEventListener(type, listener) { listeners[type] = listener; }};
  try {
    delete globalThis.__macUseWatch;
    assert.equal(settlePoll().arrived, true, 'a document with no notes arrived after the action');
    // Ticking a box changes what the page shows and not one node of it.
    for (const happens of [() => mutate(), () => listeners.change(), () => listeners.input()]) {
      settleBegin();
      assert.equal(settlePoll().touched, false);
      await new Promise(resolve => setTimeout(resolve, 2));
      happens();
      assert.equal(settlePoll().touched, true);
    }
  } finally {
    for (const [key, value] of Object.entries({MutationObserver: previous.MutationObserver, document: previous.document, __macUseWatch: previous.watch})) {
      if (value === undefined) delete globalThis[key]; else globalThis[key] = value;
    }
  }
});

test('browser_act reports settle_ms and settled; settle caps when requests stay pending', async () => {
  const {session, tabId} = await openSession(21);
  const result = await handleRequest({operation: 'browser_act', session, arguments: {action: 'scroll'}});
  assert.equal(result.settled, true);
  assert.equal(typeof result.settle_ms, 'number');
  debuggerEvent.fire({tabId}, 'Network.requestWillBeSent', {requestId: 'slow', type: 'XHR'});
  const capped = await settle(session, {pollMs: 5, quietMs: 150, idleCapMs: 2000, stillMs: 3000, pendingCapMs: 40, mark: 0});
  assert.equal(capped.settled, false);
  assert.ok(capped.settle_ms >= 40);
  // A poll that stays open under a page that no longer moves is not what the action is waiting for.
  const original = chrome.scripting.executeScript;
  chrome.scripting.executeScript = async () => [{result: {idle: 5000, touched: true}}];
  try {
    const still = await settle(session, {pollMs: 5, quietMs: 150, idleCapMs: 2000, stillMs: 20, pendingCapMs: 2000, mark: 0});
    assert.equal(still.settled, false);
    assert.ok(still.settle_ms < 1000);
  } finally { chrome.scripting.executeScript = original; }
  await handleRequest({operation: 'browser_close', session});
});

test('a link or form that would open another tab is followed in the owned one', () => {
  // Chrome shows a tab that a page opens to the user, and the session stayed on the old page: "nothing changed",
  // so run_subtask pressed the same link five times.
  const make = (tag, attributes, extra = {}) => {
    const set = new Map(Object.entries(attributes));
    return fakeElement(tag, {getAttribute: name => set.get(name) ?? null, setAttribute: (name, value) => set.set(name, value), target: () => set.get('target'), click() {}, ...extra});
  };
  const link = (target, extra) => { const element = make('A', {href: '/a', ...(target && {target})}, {innerText: `Link ${target}`, ...extra}); element.closest = selector => selector.startsWith('a[href]') ? element : null; return element; };
  const form = make('FORM', {target: '_blank'});
  const blank = link('_blank'), named = link('shop'), own = link('_self'), frame = link('panel'), plain = link('', {innerText: 'Plain'});
  const submit = make('BUTTON', {}, {innerText: 'Find', form}), apart = make('BUTTON', {formtarget: '_blank'}, {innerText: 'Apart'});
  withPage([blank, named, own, frame, plain, submit, apart], {}, () => {
    let base = null;
    globalThis.document.querySelectorAll = () => [{name: 'panel'}];
    globalThis.document.querySelector = () => base;
    const press = name => pageOperation('browser_act', {action: 'click', ref: controls().find(item => item.name === name).ref});
    for (const name of ['Link _blank', 'Link shop', 'Link _self', 'Link panel', 'Plain', 'Find', 'Apart']) press(name);
    assert.deepEqual([blank, named, own, frame, plain].map(element => element.target()), ['_self', '_self', '_self', 'panel', undefined], 'a frame of the page is part of the page');
    assert.equal(form.target(), '_self');
    assert.equal(apart.getAttribute('formtarget'), '_self');
    // Looking at a link by hovering over it does not change the page.
    const watched = link('_blank', {innerText: 'Watched', scrollIntoView() {}});
    globalThis.innerWidth = globalThis.innerHeight = 1000;
    globalThis.document.body.childNodes.push(watched);
    const {ref} = controls().find(item => item.name === 'Watched');
    resolveTarget({ref});
    assert.equal(watched.target(), '_blank');
    resolveTarget({ref, follow: true});
    assert.equal(watched.target(), '_self');
    base = {target: '_blank'};
    press('Plain');
    assert.equal(plain.target(), '_self', 'a page can say it for all its links at once');
  });
});

test('a tab that a script opened is reported once, with its address', async () => {
  const {session, tabId} = await openSession(26);
  const report = userGesture => debuggerEvent.fire({tabId}, 'Page.windowOpen', {url: 'https://example.com/print', userGesture});
  report(false);
  assert.equal((await handleRequest({operation: 'browser_snapshot', session})).tab_opened, undefined, 'Chrome blocked that one');
  report(true);
  assert.equal((await handleRequest({operation: 'browser_snapshot', session, arguments: {peek: true}})).tab_opened, undefined, 'a look that only waits must not use it up');
  assert.equal((await handleRequest({operation: 'browser_snapshot', session})).tab_opened, 'https://example.com/print');
  assert.equal((await handleRequest({operation: 'browser_snapshot', session})).tab_opened, undefined);
  // One that came up after the last look is in front of the user all the same, and this is the last answer there is.
  report(true);
  assert.deepEqual(await handleRequest({operation: 'browser_close', session}), {closed: true, released: true, tab_opened: 'https://example.com/print'});
});

test('a tab whose server never answered can still be sent somewhere else', async () => {
  // Its address stays empty until then, and every call failed with "Invalid URL" until the tab was closed.
  const {session, tabId} = await openSession(27);
  Object.assign(tabs.get(tabId), {url: '', pendingUrl: 'https://silent.test/'});
  await assert.rejects(chrome.tabs.get(tabId).then(() => handleRequest({operation: 'page', session, arguments: {action: 'get_text'}})), /silent\.test\/ has not answered yet/);
  const update = chrome.tabs.update;
  chrome.tabs.update = async (id, changes) => { const tab = await update(id, changes); delete tabs.get(id).pendingUrl; return tab; };
  try {
    assert.equal((await handleRequest({operation: 'browser_navigate', session, arguments: {url: 'https://example.com/next'}})).url, 'https://example.com/next');
  } finally { chrome.tabs.update = update; }
  await handleRequest({operation: 'browser_close', session});
});

test('a button with only an icon is named by the icon', () => {
  // Three rows of "eye" and "trash" buttons all read as the same nameless button, and nobody could view or delete one.
  const table = {innerText: 'Invoices', parentElement: null};
  const row = text => ({parentElement: {innerText: text, parentElement: table}});
  const icon = (attributes, place) => fakeElement('BUTTON', {innerText: '\u200b\ue020', attributes, ...row(place)});
  const drawn = fakeElement('BUTTON', {querySelector: selector => selector === 'use' ? {getAttribute: name => name === 'href' ? '#gear' : null} : null, ...row('Beta')});
  withPage([icon({class: 'btn icon-eye'}, 'Alpha'), icon({class: 'btn icon-trash'}, 'Alpha'), icon({class: 'btn icon-eye'}, 'Beta'), icon({class: 'btn icon-trash'}, 'Beta'), drawn], {}, () => {
    const items = controls();
    assert.deepEqual(items.map(item => [item.name, item.hint, item.place]), [['', 'btn icon-eye', 'Alpha'], ['', 'btn icon-trash', 'Alpha'], ['', 'btn icon-eye', 'Beta'], ['', 'btn icon-trash', 'Beta'], ['', '#gear', undefined]], 'the row tells equal ones apart; the gear is the only one');
    assert.match(pageOperation('browser_snapshot', {}).rows, /button \(unlabelled: btn icon-trash\)\n.*button \(unlabelled: btn icon-eye\)/);
  });
});

test('a page that has not reacted yet is given time to, one that has is not held up', async () => {
  // Save answered by a 300 ms timer. "Nothing changed" came back first, and the task was called done before
  // the page could say that the name was missing.
  const {session} = await openSession(23);
  const original = chrome.scripting.executeScript;
  const limits = {pollMs: 5, quietMs: 10, answerMs: 80, idleCapMs: 2000, stillMs: 2000, pendingCapMs: 2000};
  const run = async answersAfter => {
    const start = Date.now();
    chrome.scripting.executeScript = async () => [{result: Date.now() - start < answersAfter ? {idle: 1000, touched: false} : {idle: Date.now() - start - answersAfter, touched: true}}];
    return (await settle(session, limits)).settle_ms;
  };
  try {
    assert.ok(await run(40) >= 50, 'the change is waited for, and then the quiet after it');
    assert.ok(await run(0) < 60, 'a page that changed at once is read at once');
    assert.ok(await run(Infinity) >= 80, 'a press without any effect is reported as that in the end');
  } finally { chrome.scripting.executeScript = original; }
  await handleRequest({operation: 'browser_close', session});
});

test('a page is read when its content is there, not when its last advertisement is', async () => {
  // Of ten news and product sites the median took 5 s to open and one took 17, with the text on them after one or two.
  assert.equal(siteOf('https://api.shop.example.com/x'), 'example.com');
  assert.equal(siteOf('https://www.loja.com.br/'), 'loja.com.br');
  const {session, tabId} = await openSession(24);
  const original = chrome.scripting.executeScript, tab = tabs.get(tabId);
  const limits = {pollMs: 2, quietMs: 1, textMs: 20, stillTextMs: 150, othersMs: 60, capMs: 400};
  const time = async (page, request) => {
    if (request) debuggerEvent.fire({tabId}, 'Network.requestWillBeSent', {requestId: 'r', type: 'Fetch', request: {url: request}});
    const start = Date.now();
    chrome.scripting.executeScript = async () => [{result: {idle: 0, text: 5000, ...page?.(Date.now() - start)}}];
    await loaded(session, {}, limits);
    debuggerEvent.fire({tabId}, 'Network.loadingFinished', {requestId: 'r'});
    return Date.now() - start;
  };
  const between = (value, low, high, what) => assert.ok(value >= low && value < high, `${what}: ${value} ms`);
  try {
    tab.status = 'loading';
    between(await time(), 20, 60, 'nothing is asked for any more, only the load event is missing');
    between(await time(undefined, 'https://ads.test/bid'), 60, 150, 'an advertisement is waited for only a moment');
    between(await time(undefined, 'https://api.example.com/items'), 150, 400, 'what the site itself still owes is waited for longer');
    between(await time(() => ({text: 12}), 'https://api.example.com/items'), 400, 700, 'a shell with next to no text is not the page');
    between(await time(() => ({parsing: true})), 400, 600, 'a script holds up the rest of the document, but not for ever');
    between(await time(passed => ({parsing: passed < 500, arriving: passed < 500})), 500, 700, 'while the server still sends, half a document only looks finished');
    between(await time(passed => ({text: 5000 + Math.min(passed, 100)})), 110, 200, 'text that still grows is not all there');
    between(await time(() => ({read: true}), 'https://api.example.com/items'), 0, 20, 'the caller has it already');
    tab.pendingUrl = 'https://example.com/next';
    setTimeout(() => { delete tab.pendingUrl; }, 80);
    between(await time(), 100, 200, 'the page that is being left is not the answer');
    tab.pendingUrl = 'https://slow.test/';
    await assert.rejects(loaded(session, {}, {...limits, lateMs: 30}), /slow\.test\/ has not answered yet/, 'nor is it after waiting long enough');
    delete tab.pendingUrl;
  } finally {
    chrome.scripting.executeScript = original;
    tab.status = 'complete';
  }
  await handleRequest({operation: 'browser_close', session});
});

test('an action on a page that is still loading advertisements does not wait for them', async () => {
  const {session, tabId} = await openSession(25);
  const original = chrome.scripting.executeScript;
  const limits = {pollMs: 2, quietMs: 5, idleCapMs: 2000, stillMs: 2000, pendingCapMs: 60};
  chrome.scripting.executeScript = async () => [{result: {idle: 1000, touched: true}}];
  tabs.get(tabId).status = 'loading';
  try {
    assert.equal((await settle(session, {...limits, wasLoading: true})).settled, true);
    assert.equal((await settle(session, limits)).settled, false, 'a page the action itself opened is waited for');
  } finally {
    chrome.scripting.executeScript = original;
    tabs.get(tabId).status = 'complete';
  }
  await handleRequest({operation: 'browser_close', session});
});

test('settle stops when the user selects the tab', async () => {
  const {session, tabId} = await openSession(22);
  activeTabId = tabId;
  activated.fire({tabId});
  await assert.rejects(settle(session), /human_activity/);
  activeTabId = undefined;
  await handleRequest({operation: 'browser_close', session});
});


test('navigate refuses unsafe schemes and returns fresh page for allowed navigation', async () => {
  const {session, tabId} = await openSession(101);
  for (const url of ['javascript:alert(1)', 'file:///tmp/a', 'data:text/html,hi', 'chrome://settings']) {
    await assert.rejects(handleRequest({operation: 'browser_navigate', session, arguments: {url}}), /Only HTTP, HTTPS and about/);
  }
  for (const url of ['https://example.com/new', 'http://example.com/', 'about:blank']) {
    const result = await handleRequest({operation: 'browser_navigate', session, arguments: {url}});
    assert.equal(tabs.get(tabId).url, url);
    assert.equal(result.url, url);
  }
  await handleRequest({operation: 'browser_close', session});
});

test('trusted click and typing dispatch debugger input and keep the tab awake', async () => {
  const {session, tabId} = await openSession(102);
  debuggerCalls.length = 0;
  await handleRequest({operation: 'browser_click', session, arguments: {x: 31, y: 42, button: 'right', click_count: 2}});
  const mouseCalls = debuggerCalls.filter(c => c.method === 'Input.dispatchMouseEvent');
  assert.deepEqual(mouseCalls.map(c => c.params), [
    {type: 'mouseMoved', x: 31, y: 42},
    {type: 'mousePressed', x: 31, y: 42, button: 'right', clickCount: 1},
    {type: 'mouseReleased', x: 31, y: 42, button: 'right', clickCount: 1},
    {type: 'mouseMoved', x: 31, y: 42},
    {type: 'mousePressed', x: 31, y: 42, button: 'right', clickCount: 2},
    {type: 'mouseReleased', x: 31, y: 42, button: 'right', clickCount: 2},
  ]);
  await assert.rejects(handleRequest({operation: 'browser_click', session, arguments: {x: 1, y: 2, button: 'bad'}}), /Invalid button/);
  debuggerCalls.length = 0;
  await handleRequest({operation: 'browser_type', session, arguments: {ref: 'ref', text: 'hello', mode: 'insert_text'}});
  assert.deepEqual(debuggerCalls.find(c => c.method === 'Input.insertText').params, {text: 'hello'});
  debuggerCalls.length = 0;
  await handleRequest({operation: 'browser_type', session, arguments: {text: 'a😀', mode: 'keystrokes'}});
  assert.deepEqual(debuggerCalls.filter(c => c.method === 'Input.dispatchKeyEvent').map(c => c.params), [
    {type: 'keyDown', key: 'a', text: 'a'}, {type: 'keyUp', key: 'a'},
    {type: 'keyDown', key: '😀', text: '😀'}, {type: 'keyUp', key: '😀'},
  ]);
  // Turning emulation off around input would hide the tab again and stop it rendering.
  assert.equal(debuggerCalls.some(c => c.method === 'Emulation.setFocusEmulationEnabled'), false);
  assert.equal(attachedTabs.has(tabId), true);
  await handleRequest({operation: 'browser_close', session});
  assert.equal(attachedTabs.has(tabId), false);
});
test('dropped trusted input is reported instead of passing as a click', async () => {
  const {session} = await openSession(103);
  const execute = chrome.scripting.executeScript, send = chrome.debugger.sendCommand;
  const previous = {window: globalThis.window, document: globalThis.document};
  const listeners = {};
  let under = {tagName: 'BUTTON'};
  const click = async on => {
    chrome.debugger.sendCommand = async (source, method, params) => { if (method === 'Input.dispatchMouseEvent' && params.type === 'mouseReleased') on?.(); return send(source, method, params); };
    return handleRequest({operation: 'browser_click', session, arguments: {x: 31, y: 42}});
  };
  globalThis.window = {addEventListener(type, listener) { listeners[type] = listener; }};
  globalThis.document = {elementFromPoint: () => under};
  // Chrome passes a function on as its source. The check used a variable from outside itself, which is not
  // there in the page, and so it never said a word.
  chrome.scripting.executeScript = async ({func, args = [], ...options}) => /__macUseInput\b/.test(func.toString())
    ? [{result: (0, eval)(`(${func})`)(...args)}] : execute({func, args, ...options});
  try {
    await assert.rejects(click(), /trusted_input_not_delivered/);
    assert.equal((await click(() => listeners.mousedown())).url, 'https://example.com/');
    // Said without being sure, it would make the caller press a second time.
    await click(() => { delete globalThis.__macUseInput; });
    for (const hidden of [{tagName: 'IFRAME'}, {tagName: 'PAY-FIELD'}, {tagName: 'PAY-FORM', shadowRoot: {elementFromPoint: () => ({tagName: 'IFRAME'})}}]) { under = hidden; await click(); }
    under = {tagName: 'PAY-FORM', shadowRoot: {elementFromPoint: () => ({tagName: 'INPUT'})}};
    await assert.rejects(click(), /trusted_input_not_delivered/);
  } finally {
    chrome.scripting.executeScript = execute;
    chrome.debugger.sendCommand = send;
    delete globalThis.__macUseInput;
    for (const [key, value] of Object.entries(previous)) if (value === undefined) delete globalThis[key]; else globalThis[key] = value;
    await handleRequest({operation: 'browser_close', session});
  }
});

test('a page over plain http is read, and a read that fails says why', async () => {
  // Chrome gives randomUUID to secure pages only, so no page over plain http could be read; the reason was swallowed.
  Object.defineProperty(globalThis.crypto, 'randomUUID', {value: undefined, configurable: true});
  try { withPage([textNode('Router settings')], {}, () => assert.equal(pageOperation('browser_snapshot', {}).rows, 'Router settings')); }
  finally { delete globalThis.crypto.randomUUID; }
  const {session} = await openSession(104);
  const execute = chrome.scripting.executeScript;
  chrome.scripting.executeScript = async options => options.func.name === 'pageOperation'
    ? [{result: options.args[1].reportErrors ? {error: 'x is not a function'} : null}] : execute(options);
  try { await assert.rejects(handleRequest({operation: 'browser_snapshot', session}), /did not return a snapshot: x is not a function/); }
  finally { chrome.scripting.executeScript = execute; }
  await handleRequest({operation: 'browser_close', session});
});

test('a dialog opened by a click is reported and handled through browser_dialog', async () => {
  const {session, tabId} = await openSession(103);
  for (const action of ['accept', 'dismiss']) {
    dialogOnClick = true;
    const clicked = await handleRequest({operation: 'browser_click', session, arguments: {x: 10, y: 20}});
    dialogOnClick = false;
    assert.equal(clicked.dialog.type, 'prompt');
    const inspected = await handleRequest({operation: 'browser_dialog', session, arguments: {action: 'inspect'}});
    assert.equal(inspected.dialog.message, 'Name?');
    await handleRequest({operation: 'browser_dialog', session, arguments: {action, prompt_text: 'Ada'}});
    assert.deepEqual(debuggerCalls.filter(c => c.method === 'Page.handleJavaScriptDialog').at(-1).params, {accept: action === 'accept', promptText: 'Ada'});
    assert.equal((await handleRequest({operation: 'browser_dialog', session, arguments: {action: 'inspect'}})).dialog, null);
  }
  await handleRequest({operation: 'browser_close', session});
});

test('all new operations refuse a user-selected owned tab before dispatch', async () => {
  const {session, tabId} = await openSession(104);
  activeTabId = tabId;
  debuggerCalls.length = 0;
  for (const operation of ['browser_navigate', 'browser_click', 'browser_type', 'browser_pointer', 'browser_dialog', 'browser_set_input_files', 'browser_download', 'page']) {
    await assert.rejects(handleRequest({operation, session, arguments: {}}), /human_activity/);
  }
  assert.equal(debuggerCalls.length, 0);
  await handleRequest({operation: 'browser_close', session});
  activeTabId = undefined;
});

test('file input uses isolated ref object and backend node id; invalid paths refused', async () => {
  const {session} = await openSession(105);
  await assert.rejects(handleRequest({operation: 'browser_set_input_files', session, arguments: {ref: 'ref', paths: ['relative']}}), /absolute paths/);
  await handleRequest({operation: 'browser_set_input_files', session, arguments: {ref: 'ref', paths: ['/tmp/file.txt']}});
  assert.deepEqual(debuggerCalls.filter(c => c.method === 'DOM.setFileInputFiles').at(-1).params, {backendNodeId: 19, files: ['/tmp/file.txt']});
  await handleRequest({operation: 'browser_close', session});
});


test('pointer dispatch supports hover, wheel and drag destination', async () => {
  const {session} = await openSession(106);
  debuggerCalls.length = 0;
  for (const action of ['hover', 'right_click', 'double_click', 'scroll', 'drag']) {
    await handleRequest({operation: 'browser_pointer', session, arguments: {action, x: 1, y: 2, to_x: 30, to_y: 40, delta_x: 3, delta_y: -4}});
  }
  const events = debuggerCalls.filter(c => c.method === 'Input.dispatchMouseEvent').map(c => c.params);
  assert.ok(events.some(p => p.type === 'mouseMoved' && p.x === 1 && p.y === 2));
  assert.ok(events.some(p => p.type === 'mouseWheel' && p.deltaX === 3 && p.deltaY === -4));
  assert.ok(events.some(p => p.type === 'mouseMoved' && p.x === 30 && p.y === 40 && p.buttons === 1));
  await assert.rejects(handleRequest({operation: 'browser_pointer', session, arguments: {action: 'unknown'}}), /Unsupported pointer/);
  await handleRequest({operation: 'browser_close', session});
});

test('page reads DOM, executes JavaScript, clicks and types with selectors', async () => {
  const {session} = await openSession(107);
  assert.equal((await handleRequest({operation: 'page', session, arguments: {action: 'get_text'}})).result, 'page text');
  const query = await handleRequest({operation: 'page', session, arguments: {action: 'query_dom', css_selector: 'a', attributes: ['href']}});
  assert.deepEqual(query.result, [{tag: 'a', attributes: {href: '/next'}}]);
  assert.equal((await handleRequest({operation: 'page', session, arguments: {action: 'execute_javascript', javascript: '6 * 7'}})).result, 42);
  for (const action of ['click_element', 'insert_text', 'type_keystrokes']) {
    const result = await handleRequest({operation: 'page', session, arguments: {action, selector: '#field', text: 'a'}});
    assert.ok(Array.isArray(result.elements));
  }
  await handleRequest({operation: 'browser_close', session});
});

test('opening again uses the tab the session has, and leaves one the user took', async () => {
  // Agents opened a second page nine times in real use and were refused each time.
  const {session, tabId} = await openSession(109);
  const again = await handleRequest({operation: 'browser_open', session, arguments: {url: 'https://example.com/two'}});
  assert.equal(currentTabId, tabId);
  assert.equal(again.url, 'https://example.com/two', 'the page itself comes back, not a request to read it');
  activated.fire({tabId});
  await handleRequest({operation: 'browser_open', session, arguments: {url: 'https://example.com/three'}});
  assert.notEqual(currentTabId, tabId);
  assert.equal(tabs.get(tabId).url, 'https://example.com/two', 'the page the user is on must stay where it is');
  tabs.delete(tabId);
  await handleRequest({operation: 'browser_close', session});
});

test('a script answers with what it returned; the page comes along only when the script changed it', async () => {
  // The whole page used to come first, so clients cut the reply before the result 111 times in 540.
  const {session} = await openSession(110);
  const execute = chrome.scripting.executeScript, send = chrome.debugger.sendCommand;
  let touched = false;
  const evaluated = [];
  chrome.scripting.executeScript = async options => options.func.name === 'settlePoll' ? [{result: {idle: 1000, touched}}] : execute(options);
  const answers = [];
  chrome.debugger.sendCommand = async (source, method, params) => {
    if (method !== 'Runtime.evaluate') return send(source, method, params);
    evaluated.push(params);
    return answers.length ? answers.shift() : {result: {value: 42}};
  };
  const run = javascript => handleRequest({operation: 'page', session, arguments: {action: 'execute_javascript', javascript}});
  const refused = description => ({exceptionDetails: {text: 'Uncaught', exception: {description}}});
  try {
    assert.deepEqual(await run('6 * 7'), {result: 42, url: 'https://example.com/'});
    assert.equal(evaluated[0].awaitPromise, true);
    touched = true;
    assert.ok('elements' in await run('document.title = 1'));
    // Refused before anything ran, so it can be run again in the form that is accepted.
    answers.push(refused('SyntaxError: Illegal return statement'));
    assert.equal((await run('return 1')).result, 42);
    assert.match(evaluated.at(-1).expression, /^\(async \(\) => \{return 1/);
    // This one did run; doing it twice could repeat an effect. "Uncaught" alone said nothing 19 times.
    for (const thrown of ['ReferenceError: nope is not defined', 'SyntaxError: Illegal return statement']) {
      answers.push(refused(`${thrown}\n    at <anonymous>:1:1`));
      const before = evaluated.length;
      await assert.rejects(run('send(); nope()'), new RegExp(thrown));
      assert.equal(evaluated.length, before + 1);
    }
    answers.push({result: {value: 'x'.repeat(300000)}});
    assert.ok((await run('document.body.outerHTML')).result.length < 101000, 'a message over 1 MB takes the bridge down');
  } finally {
    chrome.scripting.executeScript = execute;
    chrome.debugger.sendCommand = send;
  }
  await handleRequest({operation: 'browser_close', session});
});

test('a line break is the Enter key in a single-line field and in keystrokes', async () => {
  // Sent as text it is dropped, so "type and submit" typed and never submitted.
  const {session} = await openSession(111);
  const execute = chrome.scripting.executeScript;
  let singleLine = true;
  chrome.scripting.executeScript = async options => options.func.name === 'resolveTarget' ? [{result: {x: 1, y: 1, singleLine}}] : execute(options);
  const typed = async args => {
    debuggerCalls.length = 0;
    await handleRequest({operation: 'browser_type', session, arguments: args});
    return debuggerCalls.filter(c => c.method.startsWith('Input.')).map(c => c.params.key ?? c.params.text);
  };
  try {
    assert.deepEqual(await typed({ref: 'ref', text: 'hello\n'}), ['hello', 'Enter', 'Enter']);
    assert.deepEqual(await typed({text: 'a\n\t', mode: 'keystrokes'}), ['a', 'a', 'Enter', 'Enter', 'Tab', 'Tab']);
    singleLine = false;
    assert.deepEqual(await typed({ref: 'ref', text: 'one\n'}), ['one\n'], 'in a text area it is a new line');
  } finally { chrome.scripting.executeScript = execute; }
  await handleRequest({operation: 'browser_close', session});
});

test('where Chrome refuses its debugger, what does not need it still works', async () => {
  // "Cannot access a chrome-extension:// URL of different extension" failed 19 calls on pages that
  // hold a frame of a password manager; a DOM click or a page script does not need the debugger.
  const attach = chrome.debugger.attach, execute = chrome.scripting.executeScript;
  chrome.debugger.attach = async () => { throw new Error('Cannot access a chrome-extension:// URL of different extension'); };
  const acted = [];
  chrome.scripting.executeScript = async options => {
    if (options.func.name === 'pageOperation' && options.args[0] === 'browser_act') acted.push(options.args[1]);
    if (options.world === 'MAIN') return [{result: {value: eval(options.args[0])}}];
    return execute(options);
  };
  try {
    const {session} = await openSession(112);
    await handleRequest({operation: 'browser_click', session, arguments: {ref: 'ref'}});
    await handleRequest({operation: 'browser_type', session, arguments: {ref: 'ref', text: 'hi', replace: true}});
    assert.deepEqual(acted.map(({action, text}) => [action, text]), [['click', undefined], ['fill', 'hi']]);
    assert.equal((await handleRequest({operation: 'page', session, arguments: {action: 'execute_javascript', javascript: '6 * 7'}})).result, 42);
    await assert.rejects(handleRequest({operation: 'browser_pointer', session, arguments: {action: 'hover', ref: 'ref'}}), /refused trusted input/);
    await handleRequest({operation: 'browser_close', session});
  } finally {
    chrome.debugger.attach = attach;
    chrome.scripting.executeScript = execute;
  }
});

test('download uses relative Chrome filename and reports completed absolute source', async () => {
  const {session} = await openSession(108);
  const result = await handleRequest({operation: 'browser_download', session, arguments: {ref: 'ref', directory: '/tmp'}});
  assert.equal(result.download_path, '/tmp/Downloads/mac-use/test');
  assert.ok(Array.isArray(result.elements));
  await handleRequest({operation: 'browser_close', session});
});


test('trusted input ref resolution refuses changed elements and coordinates outside viewport', () => {
  const button = fakeElement('BUTTON', {innerText: 'Original', scrollIntoView() {}});
  withPage([button], {}, () => {
    const {ref} = controls()[0];
    assert.deepEqual(resolveTarget({ref}), {x: 60, y: 20, href: undefined});
    // A badge over the middle of the button does not make the rest of it unusable.
    const badge = fakeElement('SPAN', {innerText: '3'});
    globalThis.document.elementFromPoint = x => x === 60 ? badge : button;
    assert.deepEqual(resolveTarget({ref}), {x: 30, y: 20, href: undefined});
    globalThis.document.elementFromPoint = () => badge;
    assert.throws(() => resolveTarget({ref}), /element is covered by span "3"/);
    globalThis.document.elementFromPoint = () => button;
    button.innerText = 'Changed';
    assert.throws(() => resolveTarget({ref}), /stale_reference/);
    for (const args of [{x: -1, y: 0}, {x: 1000, y: 0}, {x: 0, y: Infinity}, {}]) {
      assert.throws(() => resolveTarget(args), /finite viewport/);
    }
  });
});

test('an owned background tab is kept rendering from browser_open until browser_close', async () => {
  // A hidden tab renders no frames (dialogs never appear) and Chrome freezes tabs in a collapsed
  // group (page scripts never return). Toggling emulation per call left both gaps open.
  debuggerCalls.length = 0;
  const {session, tabId} = await openSession(30);
  const emulation = () => debuggerCalls.filter(c => c.method === 'Emulation.setFocusEmulationEnabled').map(c => c.params);
  assert.equal(attachedTabs.has(tabId), true);
  assert.deepEqual(emulation(), [{enabled: true}]);
  await handleRequest({operation: 'browser_snapshot', session});
  await handleRequest({operation: 'browser_act', session, arguments: {action: 'scroll'}});
  await handleRequest({operation: 'browser_click', session, arguments: {x: 3, y: 4}});
  assert.equal(attachedTabs.has(tabId), true);
  assert.deepEqual(emulation(), [{enabled: true}]);
  await handleRequest({operation: 'browser_close', session});
  assert.equal(attachedTabs.has(tabId), false);
});

test('a debugger that cannot attach does not block plain snapshots', async () => {
  // Reading the page needs only script injection; the request deadline still bounds a frozen tab.
  const attach = chrome.debugger.attach;
  chrome.debugger.attach = async () => { throw new Error('Cannot attach to this target.'); };
  try {
    const {session} = await openSession(34);
    assert.equal((await handleRequest({operation: 'browser_snapshot', session})).url, 'https://example.com/');
    await handleRequest({operation: 'browser_close', session});
  } finally { chrome.debugger.attach = attach; }
});

test('a tab the user selected is acted on only when the caller escalates', async () => {
  // Stealth is the default: selection yields the tab. Escalation is explicit and lasts one call.
  const {session, tabId} = await openSession(31);
  activeTabId = tabId;
  activated.fire({tabId});
  try {
    await assert.rejects(handleRequest({operation: 'browser_snapshot', session}), /human_activity.*allow_while_user_active/);
    await assert.rejects(handleRequest({operation: 'browser_click', session, arguments: {x: 1, y: 2}}), /human_activity/);
    const snapshot = await handleRequest({operation: 'browser_snapshot', session, arguments: {allow_while_user_active: true}});
    assert.equal(snapshot.url, 'https://example.com/');
    debuggerCalls.length = 0;
    await handleRequest({operation: 'browser_click', session, arguments: {x: 1, y: 2, allow_while_user_active: true}});
    assert.equal(debuggerCalls.filter(c => c.method === 'Input.dispatchMouseEvent').length, 3);
    await assert.rejects(handleRequest({operation: 'browser_snapshot', session, arguments: {allow_while_user_active: 'yes'}}), /must be a boolean/);
    await assert.rejects(handleRequest({operation: 'browser_act', session, arguments: {action: 'scroll'}}), /human_activity/);
    assert.deepEqual(await handleRequest({operation: 'browser_close', session}), {closed: false, released: true});
    assert.equal(tabs.has(tabId), true);
  } finally {
    activeTabId = undefined;
    tabs.delete(tabId);
  }
});

test('a page that never answers ends its request and leaves the queue serving', async () => {
  // In production Chrome froze the tab, executeScript never returned, and every later request
  // from every client timed out for eight hours behind it.
  const {session, tabId} = await openSession(32);
  const original = chrome.scripting.executeScript;
  chrome.scripting.executeScript = () => new Promise(() => {});
  try {
    await assert.rejects(runRequest({operation: 'browser_snapshot', session}, 20), /tab_unresponsive/);
  } finally { chrome.scripting.executeScript = original; }
  // The tab is closed because an injected script may already be queued in it.
  assert.equal(removedTabIds.includes(tabId), true);
  assert.deepEqual(await runRequest({operation: 'browser_status', session}, 20), {connected: true, mode: 'current_chrome_profile', hasTab: false, version: extensionVersion});
});

test('a request abandoned at its deadline cannot act when the page wakes up', async () => {
  // The user took the tab over while the page was frozen, so it could not be closed; the click
  // that was still waiting must not land on what they are doing now.
  const {session, tabId} = await openSession(33);
  const original = chrome.scripting.executeScript;
  let injections = 0;
  let wake;
  let started;
  const injected = new Promise(resolve => { started = resolve; });
  chrome.scripting.executeScript = () => {
    injections++;
    started();
    return new Promise(resolve => { wake = () => resolve([{result: undefined}]); });
  };
  try {
    const pending = runRequest({operation: 'browser_act', session, arguments: {action: 'click', ref: 'ref'}}, 20);
    await injected;
    activeTabId = tabId;
    activated.fire({tabId});
    await assert.rejects(pending, /tab_unresponsive/);
    assert.equal(tabs.has(tabId), true);
    wake();
    await new Promise(resolve => setTimeout(resolve, 10));
    assert.equal(injections, 1);
  } finally {
    chrome.scripting.executeScript = original;
    activeTabId = undefined;
    tabs.delete(tabId);
  }
});

test('a styled switch is reachable through the label that hides its checkbox', () => {
  // Slack-style switches draw a label and shrink the real checkbox to nothing, so the control
  // the task needs was missing from every snapshot.
  let clicks = 0;
  const label = fakeElement('LABEL', {innerText: 'Activate Incoming Webhooks'});
  const hidden = {getBoundingClientRect: () => ({left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0})};
  const checkbox = fakeElement('INPUT', {type: 'checkbox', value: 'on', labels: [label], click() { clicks++; }, ...hidden});
  const orphan = fakeElement('INPUT', {type: 'checkbox', ...hidden});
  const textField = fakeElement('INPUT', {type: 'text', labels: [label], ...hidden});
  withPage([checkbox, orphan, textField], {top: () => label}, () => {
    const elements = controls();
    assert.deepEqual(elements.map(item => item.name), ['Activate Incoming Webhooks']);
    assert.equal(elements[0].covered, undefined);
    pageOperation('browser_act', {action: 'click', ref: elements[0].ref});
    assert.equal(clicks, 1);
  });
});

test('a page blocked by a JavaScript dialog reports the dialog and keeps its tab', async () => {
  // prompt() and confirm() stop every script in the page until they are answered, so the call
  // that opened one never returned and took the whole bridge down with it.
  const {session, tabId} = await openSession(35);
  const original = chrome.scripting.executeScript;
  let injections = 0;
  chrome.scripting.executeScript = () => {
    injections++;
    debuggerEvent.fire({tabId}, 'Page.javascriptDialogOpening', {type: 'confirm', message: 'Delete this app?'});
    return new Promise(() => {});
  };
  try {
    const opened = await runRequest({operation: 'browser_act', session, arguments: {action: 'click', ref: 'ref'}}, 2000, 10);
    assert.equal(opened.dialog.message, 'Delete this app?');
    assert.equal(tabs.has(tabId), true);
    // Nothing else is sent to a page that cannot answer; the dialog is reported straight away.
    const again = await runRequest({operation: 'browser_snapshot', session}, 2000, 10);
    assert.equal(again.dialog.message, 'Delete this app?');
    assert.equal(injections, 1);
  } finally { chrome.scripting.executeScript = original; }
  debuggerCalls.length = 0;
  await runRequest({operation: 'browser_dialog', session, arguments: {action: 'accept'}}, 2000, 10);
  // Only the browser can answer while the page is blocked; a page-side command would hang.
  assert.deepEqual(debuggerCalls.map(c => c.method).filter(m => !m.startsWith('Runtime.evaluate')), ['Page.handleJavaScriptDialog']);
  assert.equal((await runRequest({operation: 'browser_snapshot', session}, 2000, 10)).url, 'https://example.com/');
  await handleRequest({operation: 'browser_close', session});
});

test('a hung disconnect cleanup does not hold the queue', async () => {
  // Cleanup runs on the same queue as requests; it is bounded like them.
  const {session, tabId} = await openSession(36);
  const remove = chrome.tabs.remove;
  chrome.tabs.remove = () => new Promise(() => {});
  const timeouts = [];
  const realSetTimeout = globalThis.setTimeout;
  globalThis.setTimeout = (fn, ms, ...rest) => { timeouts.push(ms); return realSetTimeout(fn, ms === 5000 ? 5 : ms, ...rest); };
  try {
    await assert.rejects(runRequest({operation: 'browser_snapshot', session, arguments: {allow_while_user_active: 1}}, 20), /must be a boolean/);
    const original = chrome.scripting.executeScript;
    chrome.scripting.executeScript = () => new Promise(() => {});
    try { await assert.rejects(runRequest({operation: 'browser_snapshot', session}, 20), /tab_unresponsive/); }
    finally { chrome.scripting.executeScript = original; }
    assert.equal(timeouts.includes(5000), true);
  } finally {
    globalThis.setTimeout = realSetTimeout;
    chrome.tabs.remove = remove;
    tabs.delete(tabId);
  }
});

test('a snapshot query returns the matching rows, even those a long page leaves out', () => {
  // A long admin page lists hundreds of links before the one button the task needs. Asking for the
  // control must find it and leave the rest out; the price next to it is text, not a control.
  const filler = Array.from({length: 2000}, (_, index) => fakeElement('A', {innerText: `Row ${index}`}));
  const remove = fakeElement('BUTTON', {innerText: 'Delete App'});
  withPage([...filler.slice(0, 1000), textNode('Price: R$ 90'), remove, ...filler.slice(1000)], {}, () => {
    const all = pageOperation('browser_snapshot', {});
    assert.ok(all.rows.length < 21000);
    assert.equal(all.rows.includes('Delete App'), false);
    assert.match(all.rows, /more rows: pass query/);
    // The list of 213 languages a button had opened was the last thing in the page, and nobody saw it.
    assert.match(all.rows, /link "Row 0"\n[^]*link "Row 1999"$/);
    const found = pageOperation('browser_snapshot', {query: 'delete app | price', elements: true});
    assert.equal(found.matches, 2);
    assert.deepEqual(found.elements.map(item => item.name), ['Delete App']);
    assert.match(found.rows, /^Price: R\$ 90\n\[.*\] button "Delete App"$/);
    let clicks = 0;
    remove.click = () => { clicks++; };
    pageOperation('browser_act', {action: 'click', ref: found.elements[0].ref});
    assert.equal(clicks, 1);
  });
});

test('after an action only the rows that changed come back, and earlier refs still work', () => {
  // A whole page after every click was cut by the client before the part that changed, and new refs
  // each time meant reading again before the next click.
  const clicks = [];
  const save = fakeElement('BUTTON', {innerText: 'Save', click() { clicks.push('save'); }});
  const counter = fakeElement('BUTTON', {innerText: 'Clicked 0 times', click() { clicks.push('counter'); }});
  const nodes = [textNode('Settings'), save, counter];
  withPage(nodes, {}, () => {
    const [saved, counted] = controls();
    pageOperation('browser_act', {action: 'click', ref: counted.ref});
    counter.innerText = 'Clicked 1 times';
    nodes.push(fakeElement('DIV', {attributes: {role: 'dialog', 'aria-label': 'Done'}, tabIndex: 0}));
    const {changes, rows} = pageOperation('browser_snapshot', {changes: true});
    assert.equal(rows, undefined);
    assert.deepEqual(changes.split('\n').map(row => row.replace(/^\[[^\]]+\] /, '')), ['button "Clicked 1 times"', 'dialog "Done"']);
    assert.ok(changes.startsWith(`[${counted.ref}]`), 'a control keeps its ref when its label changes');
    pageOperation('browser_act', {action: 'click', ref: counted.ref});
    pageOperation('browser_act', {action: 'click', ref: saved.ref});
    assert.deepEqual(clicks, ['counter', 'counter', 'save']);
    assert.equal(pageOperation('browser_snapshot', {changes: true}).changes, 'nothing on the page changed');
  });
});

test('what is typed into a long text shows in its row, wherever it goes', () => {
  // Past the start of the text the row stayed the same: a mail being written, and no sign of what was added to it.
  const mail = fakeElement('TEXTAREA', {value: 'word '.repeat(300), labels: [{innerText: 'Message', childNodes: [], contains: () => false}]});
  withPage([mail, fakeElement('BUTTON', {innerText: 'Send'})], {}, () => {
    pageOperation('browser_snapshot', {});
    mail.value += 'and the end';
    assert.match(pageOperation('browser_snapshot', {changes: true}).changes, /^\[[^\]]+\] textbox "Message" = "word .*and the end"$/);
    mail.value = `${mail.value.slice(0, 1100)}typed here ${mail.value.slice(1100)}`;
    assert.match(pageOperation('browser_snapshot', {changes: true}).changes, /\(1522 characters\)/);
    mail.value = 'word '.repeat(48);
    assert.ok(pageOperation('browser_snapshot', {changes: true}).changes.endsWith(`= "${mail.value}"`), 'nothing is left out for a few characters');
  });
});

test('a sorted table is a change', () => {
  // It has the rows it had. Told that nothing changed, the caller presses the column again and turns the order back.
  const date = fakeElement('BUTTON', {innerText: 'Date', click() {}});
  const cell = text => fakeElement('P', {matches: () => false, childNodes: [textNode(text)]});
  const nodes = [date, cell('Beta 2'), cell('R$ 90'), cell('Alpha 1'), cell('R$ 90')];
  withPage(nodes, {}, () => {
    pageOperation('browser_snapshot', {});
    // The header was looked for before it was pressed.
    pageOperation('browser_snapshot', {query: 'date'});
    assert.equal(pageOperation('browser_snapshot', {changes: true}).changes, 'nothing on the page changed');
    pageOperation('browser_snapshot', {query: 'date'});
    nodes.push(...nodes.splice(1, 2));
    assert.match(pageOperation('browser_snapshot', {changes: true}).changes, /another order/);
    assert.equal(pageOperation('browser_snapshot', {changes: true}).changes, 'nothing on the page changed');
    // One of two equal rows went: that is told as such, and not as a new order.
    nodes.splice(1, 1);
    assert.equal(pageOperation('browser_snapshot', {changes: true}).changes, '1 earlier row(s) gone');
  });
});

test('a row first seen in a search does not count as a new order', () => {
  const nodes = [fakeElement('BUTTON', {innerText: 'Save'}), fakeElement('P', {matches: () => false, childNodes: [textNode('Footer')]})];
  withPage(nodes, {}, () => {
    pageOperation('browser_snapshot', {});
    nodes.splice(1, 0, fakeElement('P', {matches: () => false, childNodes: [textNode('Total 5')]}));
    pageOperation('browser_snapshot', {query: 'total'});
    assert.equal(pageOperation('browser_snapshot', {changes: true}).changes, 'nothing on the page changed');
  });
});

test('a change that did not fit into the reply comes with the next one', () => {
  const nodes = Array.from({length: 9}, (_, index) => fakeElement('P', {matches: () => false, childNodes: [textNode(`Balance ${index}: 100`)]}));
  withPage(nodes, {}, () => {
    pageOperation('browser_snapshot', {});
    for (const [index, node] of nodes.entries()) node.childNodes[0].data = `Balance ${index}: 200`;
    const first = pageOperation('browser_snapshot', {changes: true, limit: 80}).changes;
    assert.match(first, /more rows/);
    assert.equal(first.includes('Balance 3'), false);
    const next = pageOperation('browser_snapshot', {changes: true}).changes;
    assert.match(next, /Balance 3: 200/);
    assert.equal(next.includes('Balance 0: 200'), false, 'what was shown is not shown again');
  });
});

test('a search by meaning hands out refs without counting the page as read', () => {
  // The caller asked for one thing and is shown a few rows; what else changed must still reach it.
  const save = fakeElement('BUTTON', {innerText: 'Salvar'}), balance = textNode('Balance: 100');
  withPage([save, fakeElement('P', {matches: () => false, childNodes: [balance]})], {}, () => {
    pageOperation('browser_snapshot', {});
    balance.data = 'Balance: 200';
    const found = pageOperation('browser_snapshot', {peek: true, deliver: true});
    let clicks = 0;
    save.click = () => { clicks++; };
    pageOperation('browser_act', {action: 'click', ref: found.rows.match(/\[([^\]]+)\] button/)[1]});
    assert.equal(clicks, 1);
    assert.match(pageOperation('browser_snapshot', {changes: true}).changes, /Balance: 200/);
  });
});

test('a page read before its scripts ran says so', () => {
  // One news site shows its header four seconds before anything else. Taken for the page, it has no news on it.
  const original = performance.getEntriesByType;
  withPage([textNode('Latest news')], {}, () => {
    try {
      performance.getEntriesByType = () => [{responseEnd: 1, domContentLoadedEventEnd: 0}];
      assert.match(pageOperation('browser_snapshot', {}).rows, /^Latest news\n… the page is still being built: wait_for/);
      performance.getEntriesByType = () => [{responseEnd: 1, domContentLoadedEventEnd: 9}];
      assert.equal(pageOperation('browser_snapshot', {}).rows, 'Latest news');
    } finally { performance.getEntriesByType = original; }
  });
});

test('a picture or data opened as a page of its own is read too', () => {
  withPage([], {}, () => {
    globalThis.document.body = null;
    globalThis.document.documentElement = fakeElement('svg', {matches: () => false, childNodes: [textNode('Floor plan')]});
    assert.equal(pageOperation('browser_snapshot', {}).rows, 'Floor plan');
    globalThis.document.documentElement = null;
    assert.equal(pageOperation('browser_snapshot', {}).rows, 'the page shows nothing');
  });
});

test('an answer too large for one message is refused instead of cutting the connection', () => {
  const small = {id: '1', ok: true, rows: 'x'};
  assert.equal(bounded(small), small);
  const large = bounded({id: '2', ok: true, rows: 'é'.repeat(600000)});
  assert.deepEqual([large.id, large.ok], ['2', false]);
  assert.match(large.error, /query/);
});

test('a control that is gone is never replaced by an equal one, only pointed out', () => {
  // Invoice A was removed and invoice B took its place with the same "Delete". Following the old ref to
  // it would delete B; the caller is told what is there now and decides.
  const clicks = [];
  const make = (label, name, place) => fakeElement('BUTTON', {innerText: label, click() { clicks.push(name); }, closest: selector => selector.startsWith('tr,') ? {innerText: place} : null});
  const nodes = [make('Delete', 'A', 'Invoice A'), make('Save', 'save', 'Form')];
  withPage(nodes, {}, () => {
    const [remove, save] = controls();
    for (const node of nodes) node.isConnected = false;
    nodes.splice(0, 2, make('Delete', 'B', 'Invoice B'));
    assert.throws(() => pageOperation('browser_act', {action: 'click', ref: remove.ref}), error => {
      const [, ref] = error.message.match(/^stale_reference: .* An equal one is there now: \[([^\]]+)\] button "Delete" in "Invoice B"\.$/);
      pageOperation('browser_act', {action: 'click', ref});
      return ref !== remove.ref;
    });
    assert.deepEqual(clicks, ['B'], 'the named one can be used at once');
    assert.throws(() => pageOperation('browser_act', {action: 'click', ref: save.ref}), /stale_reference: .* Take a new browser_snapshot/);
  });
});

test('what covers a control is found inside shadow roots too', () => {
  // The document answers with the host for everything in a component, so a menu laid over the button
  // inside it looked like the button itself and took the click.
  const button = fakeElement('BUTTON', {innerText: 'Save', click() {}}), menu = fakeElement('DIV', {innerText: 'Delete all'});
  let inside = menu;
  const root = {elementFromPoint: () => inside};
  const host = fakeElement('MY-BOX', {shadowRoot: root});
  root.host = host;
  button.parentNode = root;
  withPage([button], {top: () => host}, () => {
    const [item] = controls();
    assert.equal(item.covered, true);
    assert.throws(() => pageOperation('browser_act', {action: 'click', ref: item.ref}), /element is covered by div "Delete all"/);
    inside = button;
    const again = pageOperation('browser_snapshot', {changes: true}).changes;
    assert.equal(again, `no longer covered: ${item.ref}`, 'the caller last saw it marked as covered');
    pageOperation('browser_act', {action: 'click', ref: item.ref});
  });
});

test('a look at part of the page does not hide what changed in the rest', () => {
  const balance = textNode('Balance 10'), nodes = [balance, fakeElement('BUTTON', {innerText: 'Save'})];
  withPage(nodes, {}, () => {
    pageOperation('browser_snapshot', {});
    balance.data = 'Balance 20';
    assert.equal(pageOperation('browser_snapshot', {query: 'save'}).matches, 1);
    pageOperation('browser_snapshot', {peek: true});
    assert.match(pageOperation('browser_snapshot', {changes: true}).changes, /^Balance 20\n/);
    assert.equal(pageOperation('browser_snapshot', {changes: true}).changes, 'nothing on the page changed');
  });
  // A caller that opened the page with a query chose not to see the rest; it does not all come later.
  withPage(nodes, {}, () => {
    pageOperation('browser_snapshot', {query: 'save'});
    assert.equal(pageOperation('browser_snapshot', {changes: true}).changes, 'nothing on the page changed');
  });
});

test('rows say the state of a control, which of several equal ones it is, and when a plain element is clickable', () => {
  // 600 page scripts in real use mostly read what the snapshot left out: checked, disabled, expanded, hrefs.
  const table = {innerText: 'Invoices', parentElement: null};
  const row = text => ({parentElement: {innerText: text, parentElement: table}});
  const nodes = [
    fakeElement('INPUT', {type: 'checkbox', checked: true, labels: [{innerText: 'Accept', childNodes: [], contains: () => false}], value: 'on'}),
    fakeElement('DIV', {innerText: 'Dark mode', attributes: {role: 'switch', 'aria-checked': 'false'}}),
    fakeElement('INPUT', {type: 'checkbox', indeterminate: true, labels: [{innerText: 'All', childNodes: [], contains: () => false}]}),
    fakeElement('BUTTON', {innerText: 'Menu', attributes: {'aria-expanded': 'false'}, disabled: true}),
    fakeElement('BUTTON', {attributes: {class: 'btn-trash'}}),
    fakeElement('INPUT', {type: 'password', value: 'hunter2', attributes: {placeholder: 'Password'}}),
    fakeElement('DIV', {innerText: 'New board', matches: () => false, style: {cursor: 'pointer'}}),
    fakeElement('INPUT', {type: 'file', attributes: {name: 'photo'}, style: {display: 'none'}}),
    fakeElement('A', {innerText: 'Edit', attributes: {href: '/a'}, href: 'https://example.test/a', ...row('Invoice 1 Alpha')}),
    fakeElement('A', {innerText: 'Edit', attributes: {href: '/b'}, href: 'https://example.test/b', ...row('Invoice 2 Beta')}),
  ];
  withPage(nodes, {}, () => {
    const rows = pageOperation('browser_snapshot', {}).rows.split('\n').map(text => text.replace(/^\[[^\]]+\] /, ''));
    assert.deepEqual(rows, ['checkbox "Accept" checked', 'switch "Dark mode" unchecked', 'checkbox "All" partly checked', 'button "Menu" collapsed disabled', 'button (unlabelled: btn-trash)',
      'password "Password" filled',
      'div "New board"', 'file "photo"', 'link "Edit"', 'link "Edit"']);
    assert.match(pageOperation('browser_snapshot', {query: 'edit'}).rows, /link "Edit" in "Invoice 1 Alpha" -> https:\/\/example\.test\/a\n.*link "Edit" in "Invoice 2 Beta"/);
    const full = pageOperation('browser_snapshot', {elements: true});
    assert.equal(JSON.stringify(full).includes('hunter2'), false);
    // What tells the two apart is what their rows say, wherever in the row that stands.
    assert.deepEqual(full.elements.map(item => item.place).filter(Boolean), ['Invoice 1 Alpha', 'Invoice 2 Beta']);
    // run_subtask asks of each box whether the goal needs it the other way round.
    assert.deepEqual(full.elements.map(item => item.on), [true, false, ...Array(8).fill(undefined)]);
  });
});

test('the version the code reports is the one in the manifest', async () => {
  // The server decides from this value whether Chrome is running a copy too old to trust. It is
  // a constant in the code because a re-enabled extension keeps its old manifest; the two must
  // still be bumped together or a fresh install would report the wrong thing.
  const {readFile} = await import('node:fs/promises');
  const manifest = JSON.parse(await readFile(new URL('../chrome-extension/manifest.json', import.meta.url), 'utf8'));
  assert.equal(extensionVersion, manifest.version);
});
