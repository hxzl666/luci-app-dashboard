const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const REPO_ROOT = path.resolve(__dirname, '..');
const helpers = require('../htdocs/luci-static/dashboard/dashboard-data.js');
const lucideBundle = require('../htdocs/luci-static/dashboard/lucide.min.js');
const localMock = require('./local-mock.js');

/* ------------------------------------------------------------------
 * 原有核心应用状态、接口速率、域名过滤与设备分类回归单测
 * ------------------------------------------------------------------ */
test('prefers databus active apps when available', () => {
    const state = helpers.pickActiveAppState({
        online_apps: {
            total: 2,
            list: [
                { name: 'Microsoft', source: 'domain-heuristic' },
                { name: 'Google', source: 'domain-heuristic' },
            ],
        },
        app_recognition: {
            available: true,
            source: 'domain-heuristic',
            engine: 'domain-heuristic',
            class_stats: [{ name: 'cloud', time: 9 }],
        },
    }, {
        active_apps: [],
        class_stats: [],
    });

    assert.equal(state.apps.length, 2);
    assert.equal(state.apps[0].name, 'Microsoft');
    assert.equal(state.classStats[0].name, 'cloud');
    assert.equal(state.source, 'domain-heuristic');
});

test('falls back to oaf payload when databus has no active apps', () => {
    const state = helpers.pickActiveAppState({
        online_apps: { total: 0, list: [] },
        app_recognition: {
            available: false,
            source: 'none',
            engine: '',
            class_stats: [],
        },
    }, {
        active_apps: [{ name: 'WeChat', source: 'oaf' }],
        class_stats: [{ name: 'social', time: 5 }],
        active_source: 'oaf',
        engine: 'OpenAppFilter',
    });

    assert.equal(state.apps.length, 1);
    assert.equal(state.apps[0].name, 'WeChat');
    assert.equal(state.classStats[0].name, 'social');
    assert.equal(state.source, 'oaf');
});

test('uses backend rates when present', () => {
    const sample = helpers.deriveTrafficSnapshot({
        interface: 'eth0',
        tx_bytes: 5000,
        rx_bytes: 7000,
        tx_rate: 123,
        rx_rate: 456,
    }, null, 2000);

    assert.equal(sample.txRate, 123);
    assert.equal(sample.rxRate, 456);
    assert.equal(sample.nextState.tx_bytes, 5000);
    assert.equal(sample.nextState.interface, 'eth0');
});

test('computes fallback rates from byte deltas when backend rate is absent', () => {
    const previous = { interface: 'eth0', tx_bytes: 1000, rx_bytes: 2000, at: 1000 };
    const sample = helpers.deriveTrafficSnapshot({
        interface: 'eth0',
        tx_bytes: 1600,
        rx_bytes: 3200,
    }, previous, 3000);

    assert.equal(sample.txRate, 300);
    assert.equal(sample.rxRate, 600);
});

test('resets rates on interface switch to avoid bogus spikes', () => {
    const previous = { interface: 'eth0', tx_bytes: 1000, rx_bytes: 2000, at: 1000 };
    const sample = helpers.deriveTrafficSnapshot({
        interface: 'wwan0',
        tx_bytes: 200,
        rx_bytes: 300,
    }, previous, 3000);

    assert.equal(sample.txRate, 0);
    assert.equal(sample.rxRate, 0);
    assert.equal(sample.nextState.interface, 'wwan0');
});

test('filters non-domain tokens from domain rows', () => {
    const rows = helpers.filterDomainRows([
        { domain: '8.0mb', count: 3188 },
        { domain: '12.627884932z', count: 1 },
        { domain: '4.523234ms', count: 1 },
        { domain: 'openclash.sh', count: 1 },
        { domain: 'cron.err', count: 1 },
        { domain: 'daemon.info', count: 151 },
        { domain: 'l0aqo.js', count: 1 },
        { domain: 'game-rules-manage.lua', count: 1 },
        { domain: 'index-dnshuhfc.js', count: 1 },
        { domain: 'rules.list', count: 1 },
        { domain: 'fontawesome.woff2', count: 1 },
        { domain: 'proxies-lk5uj4lx.js', count: 1 },
        { domain: 'index-drfvup5k.css', count: 1 },
        { domain: 'monster-hunter-world.rules', count: 1 },
        { domain: 'fira-sans-cyrillic-ext-400-normal-dd5dapay.woff', count: 1 },
        { domain: 'idea.css', count: 1 },
        { domain: 'analytics.apis.mcafee.com', count: 5 },
        { domain: 'www.msftconnecttest.com', count: 28 },
        { domain: '127.0.0.1', count: 3 },
    ]);

    assert.deepEqual(rows.map((item) => item.domain), [
        'analytics.apis.mcafee.com',
        'www.msftconnecttest.com',
    ]);
});

test('accepts common and punycode domain shapes', () => {
    assert.equal(helpers.isLikelyDomain('chatgpt.com'), true);
    assert.equal(helpers.isLikelyDomain('xn--fiqs8s.cn'), true);
    assert.equal(helpers.isLikelyDomain('edge.microsoft.com'), true);
});

test('aggregates classStats from online_apps when class_stats is empty', () => {
    const state = helpers.pickActiveAppState({
        online_apps: {
            total: 3,
            list: [
                { name: 'WeChat', class: 'social', time: 10, source: 'domain-heuristic' },
                { name: 'QQ', class: 'social', time: 5, source: 'domain-heuristic' },
                { name: 'Google', class: 'search', time: 8, source: 'domain-heuristic' },
            ],
        },
        app_recognition: {
            available: true,
            source: 'domain-heuristic',
            engine: 'domain-heuristic',
            class_stats: [],
        },
    }, null);

    assert.equal(state.apps.length, 3);
    assert.equal(state.classStats.length, 2);

    const socialStat = state.classStats.find((s) => s.name === 'social');
    const searchStat = state.classStats.find((s) => s.name === 'search');

    assert.ok(socialStat);
    assert.ok(searchStat);
    assert.equal(socialStat.time, 2);
    assert.equal(searchStat.time, 1);
});

test('classifyDevice: gateway ip is detected as router', () => {
    const dev = { mac: 'AA:BB:CC:DD:EE:FF', ip: '192.168.1.1', name: 'iPhone' };
    assert.equal(helpers.classifyDevice(dev, '192.168.1.1'), 'router');
});

test('classifyDevice: fast keyword no longer misjudged as router (Fast-TV)', () => {
    const dev = { mac: '00:11:22:33:44:55', ip: '192.168.1.50', name: 'Fast-TV' };
    assert.equal(helpers.classifyDevice(dev, '192.168.1.1'), 'tv');
});

test('classifyDevice: smart prefix is tv/other not mobile (Smart-TV)', () => {
    const dev = { mac: '00:11:22:33:44:55', ip: '192.168.1.51', name: 'Smart-TV' };
    assert.equal(helpers.classifyDevice(dev, '192.168.1.1'), 'tv');
});

test('classifyDevice: apple OUI detected as mobile without name', () => {
    const dev = { mac: 'F0:18:98:12:34:56', ip: '192.168.1.60', name: '' };
    assert.equal(helpers.classifyDevice(dev, '192.168.1.1'), 'mobile');
});

test('classifyDevice: xiaomi name detected as mobile', () => {
    const dev = { mac: '00:11:22:33:44:55', ip: '192.168.1.61', name: 'Xiaomi-13' };
    assert.equal(helpers.classifyDevice(dev, '192.168.1.1'), 'mobile');
});

test('classifyDevice: tp-link name detected as router', () => {
    const dev = { mac: '00:11:22:33:44:55', ip: '192.168.1.62', name: 'TP-Link' };
    assert.equal(helpers.classifyDevice(dev, '192.168.1.1'), 'router');
});

test('classifyDevice: unknown name defaults to laptop', () => {
    const dev = { mac: '00:11:22:33:44:55', ip: '192.168.1.70', name: 'MyPC' };
    assert.equal(helpers.classifyDevice(dev, '192.168.1.1'), 'laptop');
});

/* ------------------------------------------------------------------
 * P1-1 / P4-15: XSS 转义与图标 URL 白名单单测
 * ------------------------------------------------------------------ */
test('escapeHtml escapes HTML tags, quotes, backticks, slashes and attributes', () => {
    const xssDeviceName = '<img src=x onerror="alert(\'xss\')">`test`=/';
    const escaped = helpers.escapeHtml(xssDeviceName);
    assert.equal(
        escaped,
        '&lt;img src&#61;x onerror&#61;&quot;alert(&#39;xss&#39;)&quot;&gt;&#96;test&#96;&#61;&#47;'
    );
    assert.ok(!escaped.includes('<'));
    assert.ok(!escaped.includes('>'));
    assert.ok(!escaped.includes('"'));
    assert.ok(!escaped.includes("'"));
    assert.equal(helpers.escapeHtml(null), '');
    assert.equal(helpers.escapeHtml(undefined), '');
    assert.equal(helpers.escapeHtml(42), '42');
});

test('safeIconUrl accepts only local app_icons PNG and blocks XSS/external paths', () => {
    assert.equal(helpers.safeIconUrl('/luci-static/resources/app_icons/1002.png'), '/luci-static/resources/app_icons/1002.png');
    assert.equal(helpers.safeIconUrl('/luci-static/resources/app_icons/app_icon-01.png'), '/luci-static/resources/app_icons/app_icon-01.png');
    assert.equal(helpers.safeIconUrl('javascript:alert(1)'), null);
    assert.equal(helpers.safeIconUrl('https://evil.example.com/1002.png'), null);
    assert.equal(helpers.safeIconUrl('/luci-static/resources/app_icons/../etc/passwd.png'), null);
    assert.equal(helpers.safeIconUrl('/luci-static/resources/app_icons/1002.png" onerror="alert(1)'), null);
});

/* ------------------------------------------------------------------
 * P2-7 / P4-15: 单设备速率差值、计数器重置单设备隔离与不可用状态单测
 * ------------------------------------------------------------------ */
test('computeDeviceRates reports unavailable when neither nlbwmon nor nft exists', () => {
    const res = helpers.computeDeviceRates({
        available: false,
        source: 'none',
        reason: 'unavailable',
        counters: [],
    }, null, 1000);

    assert.equal(res.available, false);
    assert.equal(res.reason, 'unavailable');
    assert.deepEqual(res.rates, {});
    assert.equal(helpers.lookupDeviceRate(res, { mac: 'AA:BB:CC:DD:EE:FF' }), null);
});

test('computeDeviceRates calculates delta rates and isolates single-device counter or handle reset', () => {
    // 第一次采样：建立基线，不输出假速率
    const t1 = helpers.computeDeviceRates({
        available: true,
        source: 'nft-dashboard_acct',
        counters: [
            { mac: 'aa:bb:cc:dd:ee:01', rx_bytes: 1000, tx_bytes: 500, handle: '10:11' },
            { mac: 'aa:bb:cc:dd:ee:02', rx_bytes: 4000, tx_bytes: 2000, handle: '20:21' },
            { mac: 'aa:bb:cc:dd:ee:03', rx_bytes: 8000, tx_bytes: 3000, handle: '30:31' },
        ],
    }, null, 1000);

    assert.equal(t1.available, true);
    assert.equal(t1.rates['AA:BB:CC:DD:EE:01'].valid, false);
    assert.equal(t1.rates['AA:BB:CC:DD:EE:01'].reason, 'baseline');

    // 第二次采样（+2秒）：三台设备均算出准确字节速率
    const t2 = helpers.computeDeviceRates({
        available: true,
        source: 'nft-dashboard_acct',
        counters: [
            { mac: 'AA:BB:CC:DD:EE:01', rx_bytes: 5000, tx_bytes: 1500, handle: '10:11' },
            { mac: 'AA:BB:CC:DD:EE:02', rx_bytes: 10000, tx_bytes: 4000, handle: '20:21' },
            { mac: 'AA:BB:CC:DD:EE:03', rx_bytes: 12000, tx_bytes: 5000, handle: '30:31' },
        ],
    }, t1.nextState, 3000);

    assert.equal(t2.rates['AA:BB:CC:DD:EE:01'].valid, true);
    assert.equal(t2.rates['AA:BB:CC:DD:EE:01'].rx_rate, 2000);
    assert.equal(t2.rates['AA:BB:CC:DD:EE:01'].tx_rate, 500);
    assert.equal(t2.rates['AA:BB:CC:DD:EE:02'].valid, true);
    assert.equal(t2.rates['AA:BB:CC:DD:EE:02'].rx_rate, 3000);

    // 第三次采样（+2秒）：
    // - 设备 01 字节计数器回零（counter-reset）
    // - 设备 03 nft handle 重建（即使字节更大也应判定 counter-reset）
    // - 设备 02 保持正常速率，不受其他设备重置拖累
    const t3 = helpers.computeDeviceRates({
        available: true,
        source: 'nft-dashboard_acct',
        counters: [
            { mac: 'AA:BB:CC:DD:EE:01', rx_bytes: 200, tx_bytes: 100, handle: '10:11' },
            { mac: 'AA:BB:CC:DD:EE:02', rx_bytes: 16000, tx_bytes: 6000, handle: '20:21' },
            { mac: 'AA:BB:CC:DD:EE:03', rx_bytes: 20000, tx_bytes: 9000, handle: '99:100' },
        ],
    }, t2.nextState, 5000);

    assert.equal(t3.rates['AA:BB:CC:DD:EE:01'].valid, false);
    assert.equal(t3.rates['AA:BB:CC:DD:EE:01'].reason, 'counter-reset');
    assert.equal(t3.rates['AA:BB:CC:DD:EE:03'].valid, false);
    assert.equal(t3.rates['AA:BB:CC:DD:EE:03'].reason, 'counter-reset');
    assert.equal(t3.rates['AA:BB:CC:DD:EE:02'].valid, true);
    assert.equal(t3.rates['AA:BB:CC:DD:EE:02'].rx_rate, 3000);
    assert.equal(t3.rates['AA:BB:CC:DD:EE:02'].tx_rate, 1000);

    // 第四次采样（+2秒）：重置过的设备 01 与 03 从新基线恢复正常速率计算
    const t4 = helpers.computeDeviceRates({
        available: true,
        source: 'nft-dashboard_acct',
        counters: [
            { mac: 'AA:BB:CC:DD:EE:01', rx_bytes: 2200, tx_bytes: 500, handle: '10:11' },
            { mac: 'AA:BB:CC:DD:EE:02', rx_bytes: 18000, tx_bytes: 7000, handle: '20:21' },
            { mac: 'AA:BB:CC:DD:EE:03', rx_bytes: 24000, tx_bytes: 11000, handle: '99:100' },
        ],
    }, t3.nextState, 7000);

    assert.equal(t4.rates['AA:BB:CC:DD:EE:01'].valid, true);
    assert.equal(t4.rates['AA:BB:CC:DD:EE:01'].rx_rate, 1000);
    assert.equal(t4.rates['AA:BB:CC:DD:EE:01'].tx_rate, 200);
    assert.equal(t4.rates['AA:BB:CC:DD:EE:03'].valid, true);
    assert.equal(t4.rates['AA:BB:CC:DD:EE:03'].rx_rate, 2000);

    const lookedUp = helpers.lookupDeviceRate(t4, { mac: 'AA:BB:CC:DD:EE:01' });
    assert.equal(lookedUp.rx_rate, 1000);
});

/* ------------------------------------------------------------------
 * P2-8 / P4-15: DHCP + ARP + WiFi assoclist 三源按 MAC 去重合并单测
 * ------------------------------------------------------------------ */
test('mergeDevices deduplicates DHCP, ARP and WiFi assoclist by normalized MAC', () => {
    const merged = helpers.mergeDevices({
        dhcp: [
            { mac: 'aa-bb-cc-dd-ee-01', ip: '192.168.1.10', hostname: 'Alice-Phone' },
            { mac: 'aa:bb:cc:dd:ee:02', ip: '192.168.1.20', hostname: '*' },
            { mac: 'aa:bb:cc:dd:ee:03', ip: '192.168.1.30', hostname: 'Offline-Printer' },
            { mac: '00:00:00:00:00:00', ip: '192.168.1.99', hostname: 'InvalidZero' },
        ],
        arp: [
            // ARP IP 变更后应覆盖旧租约 IP，且 flags=0x2 判定在线
            { mac: 'AA:BB:CC:DD:EE:01', ip: '192.168.1.11', flags: '0x2' },
            // flags=0x0 为未完成 ARP 表项，不应误判在线
            { mac: 'AA:BB:CC:DD:EE:03', ip: '192.168.1.30', flags: '0x0' },
        ],
        wifi: [
            // 多频段出现同一 MAC 时取信号更强者
            { mac: 'aa:bb:cc:dd:ee:01', signal: -65, ifname: 'phy0-ap0' },
            { mac: 'AA:BB:CC:DD:EE:01', signal: -48, ifname: 'phy1-ap0' },
            // 仅出现在 WiFi assoclist 的纯无线设备也应合并为在线
            { mac: 'aa:bb:cc:dd:ee:02', signal: -55, ifname: 'phy1-ap0' },
        ],
    }, {
        'aa-bb-cc-dd-ee-02': '客厅平板',
    });

    assert.equal(merged.length, 3);

    const dev1 = merged.find((d) => d.mac === 'AA:BB:CC:DD:EE:01');
    assert.ok(dev1);
    assert.equal(dev1.active, true);
    assert.equal(dev1.ip, '192.168.1.11');
    assert.equal(dev1.name, 'Alice-Phone');
    assert.deepEqual(dev1.sources, ['dhcp', 'arp', 'wifi']);
    assert.equal(dev1.wifi.signal, -48);
    assert.equal(dev1.wifi.ifname, 'phy1-ap0');

    const dev2 = merged.find((d) => d.mac === 'AA:BB:CC:DD:EE:02');
    assert.ok(dev2);
    assert.equal(dev2.active, true);
    assert.equal(dev2.alias, '客厅平板');
    assert.equal(dev2.name, '客厅平板');

    const dev3 = merged.find((d) => d.mac === 'AA:BB:CC:DD:EE:03');
    assert.ok(dev3);
    assert.equal(dev3.active, false);
    assert.equal(dev3.name, 'Offline-Printer');
});

/* ------------------------------------------------------------------
 * P5-16 / P5-17: UCI 配置归一化与恢复默认布局单测
 * ------------------------------------------------------------------ */
test('normalizeDashboardConfig filters unknown card IDs and sanitizes MAC aliases', () => {
    const cfg = helpers.normalizeDashboardConfig({
        hidden_cards: ['traffic', 'unknown-card', 'traffic', 'devices'],
        aliases: {
            'f0-18-98-aa-bb-cc': '  我的手机\n',
            'invalid-mac': 'Hacker',
            '11:22:33:44:55:66': '*',
        },
    });

    assert.deepEqual(cfg.hidden_cards, ['traffic', 'devices']);
    assert.deepEqual(cfg.aliases, { 'F0:18:98:AA:BB:CC': '我的手机' });
    assert.deepEqual(helpers.defaultDashboardConfig(), { hidden_cards: [], aliases: {} });
});

/* ------------------------------------------------------------------
 * P2-6 / P3-10 / P3-12 / P4-13 / P4-14: 生产包无 mock、单轮询、图标子集与版本单一来源断言
 * ------------------------------------------------------------------ */
test('production assets contain zero mock code and use single-flight hidden-aware setTimeout polling', () => {
    const prodJs = fs.readFileSync(path.join(REPO_ROOT, 'htdocs/luci-static/dashboard/dashboard.js'), 'utf8');
    const prodDataJs = fs.readFileSync(path.join(REPO_ROOT, 'htdocs/luci-static/dashboard/dashboard-data.js'), 'utf8');
    const mainHtm = fs.readFileSync(path.join(REPO_ROOT, 'luasrc/view/dashboard/main.htm'), 'utf8');

    for (const content of [prodJs, prodDataJs, mainHtm]) {
        assert.ok(!content.includes('getMockData'), 'production file must not contain getMockData');
        assert.ok(!content.includes('mockTx'), 'production file must not contain mockTx');
        assert.ok(!content.includes('mockRx'), 'production file must not contain mockRx');
    }

    assert.equal(typeof localMock.createLocalDebugDatabusSnapshot, 'function');
    assert.ok(prodJs.includes('document.hidden'), 'dashboard.js must pause when document.hidden');
    assert.ok(prodJs.includes('visibilitychange'), 'dashboard.js must resume on visibilitychange');
    assert.ok(prodJs.includes('pollInFlight'), 'dashboard.js must guard in-flight requests');
    assert.ok(prodJs.includes('setTimeout'), 'dashboard.js must chain polling via setTimeout');
    assert.ok(prodJs.includes('X-CSRF-Token'), 'dashboard.js must send X-CSRF-Token');
    assert.ok(prodJs.includes('escapeHtml'), 'dashboard.js must escape untrusted HTML fields');
    assert.ok(!/setInterval\s*\(\s*(refresh|loadDomains|loadStaticInfo|loadDevices)/.test(prodJs));
});

test('slimmed lucide.min.js covers every data-lucide icon used in template and JS', () => {
    const prodJs = fs.readFileSync(path.join(REPO_ROOT, 'htdocs/luci-static/dashboard/dashboard.js'), 'utf8');
    const mainHtm = fs.readFileSync(path.join(REPO_ROOT, 'luasrc/view/dashboard/main.htm'), 'utf8');
    const lucideStat = fs.statSync(path.join(REPO_ROOT, 'htdocs/luci-static/dashboard/lucide.min.js'));

    assert.ok(lucideStat.size < 30 * 1024, `expected slimmed lucide.min.js < 30KB, got ${lucideStat.size}`);

    const toPascal = (s) => s.split('-').map((p) => p.charAt(0).toUpperCase() + p.slice(1)).join('');
    const matches = [...(mainHtm + '\n' + prodJs).matchAll(/data-lucide="([a-z0-9-]+)"/g)];
    assert.ok(matches.length >= 15);
    for (const m of matches) {
        const key = toPascal(m[1]);
        assert.ok(Array.isArray(lucideBundle.icons[key]), `missing icon ${m[1]} (${key}) in lucide.min.js`);
    }
});

test('version 0.3.2 is consistent across Makefile, install.sh, package.json, controller and CI SHA256SUMS', () => {
    const rootMk = fs.readFileSync(path.join(REPO_ROOT, 'Makefile'), 'utf8');
    const mkMatch = rootMk.match(/^PKG_VERSION:=(\S+)/m);
    assert.ok(mkMatch, 'Makefile must define PKG_VERSION');
    const pkgVer = mkMatch[1];
    assert.equal(pkgVer, '0.3.2');

    const pkgJson = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'package.json'), 'utf8'));
    assert.equal(pkgJson.version, pkgVer);

    const installSh = fs.readFileSync(path.join(REPO_ROOT, 'install.sh'), 'utf8');
    assert.ok(installSh.includes(`PKG_VERSION_DEFAULT="\${PKG_VERSION_DEFAULT:-${pkgVer}}"`));
    assert.ok(installSh.includes('hxzl666/luci-app-dashboard'));
    assert.ok(installSh.includes('SHA256SUMS'));

    const luaCtrl = fs.readFileSync(path.join(REPO_ROOT, 'luasrc/controller/dashboard.lua'), 'utf8');
    assert.ok(luaCtrl.includes(`DASHBOARD_VERSION = "${pkgVer}"`));

    const releaseYml = fs.readFileSync(path.join(REPO_ROOT, '.github/workflows/release.yml'), 'utf8');
    assert.ok(releaseYml.includes('SHA256SUMS'));
    assert.ok(releaseYml.includes('APK_STATIC_SHA256'));
    assert.equal(fs.existsSync(path.join(REPO_ROOT, '.github/bin/apk.static')), false);
});

test('install.sh SHA256 verifier accepts valid checksum and rejects tampered file', () => {
    const os = require('node:os');
    const crypto = require('node:crypto');
    const { execFileSync } = require('node:child_process');

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dash-sha256-test-'));
    try {
        const goodContent = Buffer.from('luci-app-dashboard-0.3.0-test-payload\n', 'utf8');
        const goodHash = crypto.createHash('sha256').update(goodContent).digest('hex');
        const pkgFile = path.join(tmpDir, 'luci-app-dashboard.ipk');
        const sumsFile = path.join(tmpDir, 'SHA256SUMS');

        fs.writeFileSync(pkgFile, goodContent);
        fs.writeFileSync(sumsFile, `${goodHash}  luci-app-dashboard.ipk\n`);

        const installSh = fs.readFileSync(path.join(REPO_ROOT, 'install.sh'), 'utf8');
        // 抽取 install.sh 中的 compute_sha256 / lookup_expected_sha256 / verify_asset_sha256 纯函数段进行实测
        const fnStart = installSh.indexOf('compute_sha256() {');
        const fnEnd = installSh.indexOf('download() {');
        assert.ok(fnStart > 0 && fnEnd > fnStart);
        const fnSnippet = installSh.slice(fnStart, fnEnd);

        const verifyOut = execFileSync('/bin/sh', ['-e', '-u', '-c', `
INSTALL_DIR="$1"
${fnSnippet}
verify_asset_sha256 "luci-app-dashboard.ipk" "$INSTALL_DIR/luci-app-dashboard.ipk"
`, 'sh', tmpDir], { encoding: 'utf8' });
        assert.ok(verifyOut.includes('SHA256 verified: luci-app-dashboard.ipk'));

        // 篡改文件后必须校验失败并删除被篡改文件
        fs.writeFileSync(pkgFile, Buffer.from('tampered-payload\n', 'utf8'));
        let failed = false;
        try {
            execFileSync('/bin/sh', ['-e', '-u', '-c', `
INSTALL_DIR="$1"
${fnSnippet}
verify_asset_sha256 "luci-app-dashboard.ipk" "$INSTALL_DIR/luci-app-dashboard.ipk"
`, 'sh', tmpDir], { encoding: 'utf8', stdio: 'pipe' });
        } catch (err) {
            failed = true;
            assert.ok(String(err.stderr || '').includes('SHA256 mismatch'));
        }
        assert.equal(failed, true);
        assert.equal(fs.existsSync(pkgFile), false, 'tampered asset must be deleted on checksum failure');
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

/* ------------------------------------------------------------------
 * 复审返修专项回归单测（P3-1 / P3-2 / P4-1 / P4-2 / P5-1 / P5-2 / 纵深防御）
 * ------------------------------------------------------------------ */
test('P3-1: install.sh apk binary fallback repacks local dashboard-core apk and leaves zero partial files on failure', () => {
    const os = require('node:os');
    const { execFileSync } = require('node:child_process');

    const installSh = fs.readFileSync(path.join(REPO_ROOT, 'install.sh'), 'utf8');
    const apkAddStart = installSh.indexOf('apk_add_local() {');
    const apkAddEnd = installSh.indexOf('install_luci_compat_dependencies() {');
    const svcStart = installSh.indexOf('write_service_file() {');
    const svcEnd = installSh.indexOf('cleanup_legacy_kmod() {');
    assert.ok(apkAddStart > 0 && apkAddEnd > apkAddStart);
    assert.ok(svcStart > 0 && svcEnd > svcStart);

    const helperSnippet = installSh.slice(apkAddStart, apkAddEnd) + '\n' + installSh.slice(svcStart, svcEnd);
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dash-apk-repack-test-'));

    try {
        const fakeBinDir = path.join(tmpDir, 'bin');
        const installWorkDir = path.join(tmpDir, 'work');
        const targetRoot = path.join(tmpDir, 'rootfs');
        fs.mkdirSync(fakeBinDir, { recursive: true });
        fs.mkdirSync(installWorkDir, { recursive: true });
        fs.mkdirSync(path.join(targetRoot, 'usr/bin'), { recursive: true });
        fs.mkdirSync(path.join(targetRoot, 'etc/init.d'), { recursive: true });

        const rawCore = path.join(installWorkDir, 'dashboard-core-aarch64-25.12');
        const appApk = path.join(installWorkDir, 'luci-app-dashboard-25.12.apk');
        const i18nApk = path.join(installWorkDir, 'luci-i18n-dashboard-zh-cn-25.12.apk');
        fs.writeFileSync(rawCore, '#!/bin/sh\necho core-ok\n', { mode: 0o755 });
        fs.writeFileSync(appApk, 'mock-app-apk', 'utf8');
        fs.writeFileSync(i18nApk, 'mock-i18n-apk', 'utf8');

        // 模拟 OpenWrt 25.x apk：要求 add 事务中必须同时包含本地打包的 dashboard-core apk 才放行 luci-app-dashboard
        const fakeApk = path.join(fakeBinDir, 'apk');
        fs.writeFileSync(fakeApk, `#!/bin/sh
set -eu
if [ "\${1:-}" = "--print-arch" ]; then
    echo "aarch64_cortex-a72"
    exit 0
fi
if [ "\${1:-}" = "mkpkg" ]; then
    if [ "\${FAKE_MKPKG_FAIL:-0}" = "1" ]; then
        exit 1
    fi
    out=""
    files_dir=""
    arch_val=""
    name_val=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --output) out="$2"; shift 2 ;;
            --files) files_dir="$2"; shift 2 ;;
            --info)
                case "$2" in
                    name:*) name_val="\${2#name:}" ;;
                    arch:*) arch_val="\${2#arch:}" ;;
                esac
                shift 2 ;;
            *) shift ;;
        esac
    done
    [ "$name_val" = "dashboard-core" ] || exit 2
    [ "$arch_val" = "aarch64_cortex-a72" ] || exit 3
    [ -x "$files_dir${targetRoot}/usr/bin/dashboard-core" ] || exit 4
    [ -x "$files_dir${targetRoot}/etc/init.d/dashboard-core" ] || exit 4
    tar -czf "$out" -C "$files_dir" .
    exit 0
fi
if [ "\${1:-}" = "add" ]; then
    shift
    if [ "\${FAKE_ADD_FAIL:-0}" = "1" ]; then
        exit 1
    fi
    has_no_net=0
    has_untrusted=0
    has_non_repo=0
    core_tar=""
    has_app=0
    has_i18n=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --no-network) has_no_net=1 ;;
            --allow-untrusted) has_untrusted=1 ;;
            --force-non-repository) has_non_repo=1 ;;
            *dashboard-core-local-aarch64_cortex-a72.apk) core_tar="$1" ;;
            *luci-app-dashboard-25.12.apk) has_app=1 ;;
            *luci-i18n-dashboard-zh-cn-25.12.apk) has_i18n=1 ;;
        esac
        shift
    done
    [ "$has_no_net" = "1" ] && [ "$has_untrusted" = "1" ] && [ "$has_non_repo" = "1" ] || exit 5
    [ -n "$core_tar" ] && [ "$has_app" = "1" ] && [ "$has_i18n" = "1" ] || exit 6
    unpack_dir="${installWorkDir}/apk-unpack-$$"
    rm -rf "$unpack_dir"
    mkdir -p "$unpack_dir"
    tar -xzf "$core_tar" -C "$unpack_dir"
    [ -d "$unpack_dir${targetRoot}" ] || exit 7
    cp -a "$unpack_dir${targetRoot}/." "${targetRoot}/"
    rm -rf "$unpack_dir"
    exit 0
fi
exit 9
`, { mode: 0o755 });

        const coreBinTarget = path.join(targetRoot, 'usr/bin/dashboard-core');
        const coreSvcTarget = path.join(targetRoot, 'etc/init.d/dashboard-core');

        const runSnippet = (extraEnv) => execFileSync('/bin/sh', ['-e', '-u', '-c', `
PATH="${fakeBinDir}:\${PATH:-/usr/bin:/bin}"
export PATH
PKG_MGR="apk"
PKG_VERSION_DEFAULT="0.3.0"
ARCH="aarch64"
CORE_ASSET="dashboard-core-aarch64-25.12"
APP_ASSET="luci-app-dashboard-25.12.apk"
INSTALL_DIR="${installWorkDir}"
CORE_BIN="${coreBinTarget}"
CORE_SERVICE="${coreSvcTarget}"
CORE_LISTEN="127.0.0.1:19090"
${helperSnippet}
install_apk_with_repacked_core "${rawCore}" "${appApk}" "${i18nApk}"
`], {
            encoding: 'utf8',
            stdio: 'pipe',
            env: Object.assign({}, process.env, extraEnv || {}),
        });

        // 1) mkpkg 失败：必须干净报错退出，且绝不半装二进制或 init 脚本
        assert.throws(() => runSnippet({ FAKE_MKPKG_FAIL: '1' }), /no partial installation/);
        assert.equal(fs.existsSync(coreBinTarget), false);
        assert.equal(fs.existsSync(coreSvcTarget), false);

        // 2) apk add 失败：同样绝不残留半装文件
        assert.throws(() => runSnippet({ FAKE_ADD_FAIL: '1' }), /Aborted cleanly/);
        assert.equal(fs.existsSync(coreBinTarget), false);
        assert.equal(fs.existsSync(coreSvcTarget), false);

        // 3) 正常路径：mkpkg 本地重打包本机架构 + apk add --no-network 原子联装成功
        const okOut = runSnippet({});
        assert.ok(okOut.includes('Repacking verified dashboard-core-aarch64-25.12'));
        assert.equal(fs.existsSync(coreBinTarget), true);
        assert.equal(fs.existsSync(coreSvcTarget), true);
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('P3-2: main.htm removes render-blocking echarts script and dashboard.js lazy-loads echarts with documented rationale', () => {
    const mainHtm = fs.readFileSync(path.join(REPO_ROOT, 'luasrc/view/dashboard/main.htm'), 'utf8');
    const prodJs = fs.readFileSync(path.join(REPO_ROOT, 'htdocs/luci-static/dashboard/dashboard.js'), 'utf8');
    const readme = fs.readFileSync(path.join(REPO_ROOT, 'README.md'), 'utf8');

    assert.ok(!/<script[^>]+src="[^"]*echarts\.min\.js/.test(mainHtm), 'main.htm must not synchronously load echarts.min.js');
    assert.ok(mainHtm.includes('data-echarts-src="/luci-static/dashboard/echarts.min.js?v=<%=pcdata(_dash_ver)%>"'));
    assert.ok(prodJs.includes('function loadEchartsScript()'));
    assert.ok(prodJs.includes('requestLineChartRender'));
    assert.ok(prodJs.includes('requestDonutChartRender'));
    assert.ok(readme.includes('echarts.min.js') && readme.includes('保留本地完整构建包的理由'));
});

test('P4-1: release.yml configures multi-source non-WAF CDN + archive fallbacks for apk.static with strict SHA256 checks', () => {
    const releaseYml = fs.readFileSync(path.join(REPO_ROOT, '.github/workflows/release.yml'), 'utf8');

    assert.ok(releaseYml.includes('dl-cdn.alpinelinux.org/alpine/'));
    assert.ok(releaseYml.includes('mirrors.edge.kernel.org/alpine/'));
    assert.ok(releaseYml.includes('mirrors.aliyun.com/alpine/'));
    assert.ok(releaseYml.includes('apk-tools-static-'));
    assert.ok(releaseYml.includes('APK_TOOLS_PKG_SHA256'));
    assert.ok(releaseYml.includes('APK_STATIC_SHA256'));
    assert.ok(releaseYml.includes('APK_STATIC_GITLAB_3_0_15_SHA256'));
    assert.ok(releaseYml.includes('APK_STATIC_GITLAB_3_0_8_SHA256'));
    assert.ok(releaseYml.includes('verify_sha256_exact'));
});

test('P4-2 & P5-1: input.css and dashboard.css are synchronized and include h-[420px], min-w-0, min-h-[160px]', () => {
    const inputCss = fs.readFileSync(path.join(REPO_ROOT, 'htdocs/luci-static/dashboard/input.css'), 'utf8');
    const builtCss = fs.readFileSync(path.join(REPO_ROOT, 'htdocs/luci-static/dashboard/dashboard.css'), 'utf8');

    const requiredCustomSelectors = [
        '.dash-toolbar',
        '.dash-tailwind-scope .dash-btn',
        '.dash-tailwind-scope .dash-btn-primary',
        '.dash-badge',
        '.dash-badge-amber',
        '.dash-badge-blue',
        '.dash-badge-gray',
        '.dash-badge-green',
        '.dash-tailwind-scope .dash-card-chip',
        '.dash-tailwind-scope .dash-card-chip.is-hidden',
        '.dash-tailwind-scope .dash-input',
        '.dash-tailwind-scope .dash-icon-btn',
        '.dash-alias-box',
        '.dash-subnote',
    ];
    for (const sel of requiredCustomSelectors) {
        assert.ok(inputCss.includes(sel), `input.css missing custom selector: ${sel}`);
        assert.ok(builtCss.includes(sel), `dashboard.css missing custom selector: ${sel}`);
    }

    const requiredTailwindClasses = [
        '.h-\\[420px\\]',
        '.min-w-0',
        '.min-h-\\[160px\\]',
        '.from-blue-400',
        '.to-indigo-500',
        '.lg\\:col-span-12',
        '.lg\\:grid-cols-1',
    ];
    for (const cls of requiredTailwindClasses) {
        assert.ok(builtCss.includes(cls), `dashboard.css missing compiled Tailwind utility: ${cls}`);
    }
});

test('P5-2 & defense-in-depth: po/zh_Hans rationale documented and dashboard.lua rejects empty HTTP_HOST in Origin/Referer check', () => {
    const poFile = fs.readFileSync(path.join(REPO_ROOT, 'po/zh_Hans/dashboard.po'), 'utf8');
    const makefile = fs.readFileSync(path.join(REPO_ROOT, 'Makefile'), 'utf8');
    const readme = fs.readFileSync(path.join(REPO_ROOT, 'README.md'), 'utf8');
    const luaCtrl = fs.readFileSync(path.join(REPO_ROOT, 'luasrc/controller/dashboard.lua'), 'utf8');

    assert.ok(poFile.includes('Language: zh_Hans'));
    assert.ok(poFile.includes('luci-i18n-dashboard-zh-cn'));
    assert.ok(makefile.includes('po/zh_Hans/'));
    assert.ok(readme.includes('po/zh_Hans'));

    assert.ok(luaCtrl.includes('if not origin_host or host == "" or origin_host ~= host then'));
    assert.ok(luaCtrl.includes('if not referer_host or host == "" or referer_host ~= host then'));
    assert.ok(!luaCtrl.includes('host ~= "" and origin_host ~= host'));
    assert.ok(!luaCtrl.includes('host ~= "" and referer_host ~= host'));
});

test('v0.3.2 databus never 500s: lock flags, pcall degradation guards', () => {
    const lua = fs.readFileSync(path.join(REPO_ROOT, 'luasrc/controller/dashboard.lua'), 'utf8');
    const oaf = fs.readFileSync(path.join(REPO_ROOT, 'luasrc/controller/api/oaf.lua'), 'utf8');
    // raw fopen-style flag string must not be passed to nixio.open
    assert.ok(!/nixio\.open\(\s*lock_path,\s*"wronly"/.test(lua));
    assert.ok(!/nixio\.open\(\s*lock_path,\s*"wronly"/.test(oaf));
    assert.ok(/pcall\(nixio\.open, lock_path, nixio\.open_flags\("creat", "wronly"\)/.test(lua) || lua.includes('nixio.open_flags("creat", "wronly")'));
    // fetch / fallback / enrich each guarded so one throw degrades instead of 500
    assert.ok(lua.includes('pcall(fetch_dashboard_core_databus)'));
    assert.ok(lua.includes('pcall(build_fallback_databus)'));
    assert.ok(lua.includes('pcall(enrich_databus, data)'));
    assert.ok(lua.includes('pcall(jsonc.stringify'));
    assert.ok(lua.includes('pcall(check_session)'));
    // optional modules must not kill controller load
    assert.ok(lua.includes('pcall(require, "luci.model.uci")'));
    assert.ok(lua.includes('pcall(require, "luci.i18n")'));
});
