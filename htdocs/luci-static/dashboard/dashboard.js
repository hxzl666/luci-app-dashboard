(function() {
    'use strict';

    function refreshLucideIcons() {
        if (typeof lucide !== 'undefined' && typeof lucide.createIcons === 'function') {
            lucide.createIcons();
        }
    }

    refreshLucideIcons();

    const dashboardData = window.DashboardData || {};
    const escapeHtml = typeof dashboardData.escapeHtml === 'function'
        ? dashboardData.escapeHtml
        : function(value) {
            if (value === null || value === undefined) return '';
            const map = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;', '`': '&#96;', '=': '&#61;', '/': '&#47;' };
            return String(value).replace(/[&<>"'`=/]/g, function(ch) { return map[ch]; });
        };
    const safeIconUrl = typeof dashboardData.safeIconUrl === 'function'
        ? dashboardData.safeIconUrl
        : function(url) {
            const value = String(url || '').trim();
            return /^\/luci-static\/resources\/app_icons\/[A-Za-z0-9_-]{1,64}\.png$/.test(value) ? value : null;
        };
    const toSafeCount = typeof dashboardData.toSafeCount === 'function'
        ? dashboardData.toSafeCount
        : function(value) {
            const n = Number(value);
            return Number.isFinite(n) && n > 0 ? Math.floor(n) : 0;
        };
    const pickActiveAppState = dashboardData.pickActiveAppState;
    const deriveTrafficSnapshot = dashboardData.deriveTrafficSnapshot;
    const filterDomainRows = dashboardData.filterDomainRows;
    const classifyDevice = dashboardData.classifyDevice;
    const mergeDevices = dashboardData.mergeDevices;
    const computeDeviceRates = dashboardData.computeDeviceRates;
    const lookupDeviceRate = dashboardData.lookupDeviceRate;
    const normalizeDashboardConfig = dashboardData.normalizeDashboardConfig;
    const defaultDashboardConfig = dashboardData.defaultDashboardConfig;
    const CARD_IDS = Array.isArray(dashboardData.CARD_IDS) ? dashboardData.CARD_IDS : [
        'summary', 'network', 'traffic', 'app-dist', 'active-apps',
        'top-domains', 'system', 'devices', 'realtime-domains',
    ];

    const CARD_LABELS = {
        'summary': '核心概览',
        'network': '网络接口',
        'traffic': '实时流量',
        'app-dist': '应用分布',
        'active-apps': '活跃应用',
        'top-domains': '热门域名',
        'system': '系统信息',
        'devices': '在线设备',
        'realtime-domains': '实时域名',
    };

    function getApiBase() {
        const h = window.location.pathname || '';
        return h.includes('/admin/')
            ? h.split('/admin/')[0] + '/admin/dashboard/api'
            : '/cgi-bin/luci/admin/dashboard/api';
    }

    function getCsrfToken() {
        const root = document.getElementById('dashboard-app');
        const attrToken = root ? (root.getAttribute('data-csrf-token') || '') : '';
        if (attrToken) return attrToken;
        if (window.L && window.L.env && window.L.env.token) return String(window.L.env.token);
        return '';
    }

    function buildAuthHeaders(extra) {
        const headers = Object.assign({ 'Accept': 'application/json' }, extra || {});
        const token = getCsrfToken();
        if (token) {
            headers['X-CSRF-Token'] = token;
        }
        return headers;
    }

    async function fetchDatabus() {
        const url = `${getApiBase()}/databus?t=${Date.now()}`;
        const res = await fetch(url, {
            method: 'GET',
            credentials: 'same-origin',
            headers: buildAuthHeaders(),
        });
        if (!res.ok) {
            throw new Error(`HTTP ${res.status}`);
        }
        const payload = await res.json();
        if (payload && payload.error) {
            throw new Error(String(payload.error));
        }
        return payload;
    }

    async function postDashboardConfig(bodyObj) {
        const url = `${getApiBase()}/config`;
        const res = await fetch(url, {
            method: 'POST',
            credentials: 'same-origin',
            headers: buildAuthHeaders({ 'Content-Type': 'application/json' }),
            body: JSON.stringify(bodyObj || {}),
        });
        const payload = await res.json().catch(function() { return null; });
        if (!res.ok || !payload || payload.error) {
            throw new Error((payload && payload.error) ? String(payload.error) : `HTTP ${res.status}`);
        }
        return payload.config;
    }

    function initNavButtons() {
        const navButtons = document.querySelectorAll('.dash-nav-button[data-nav-target]');
        navButtons.forEach(function(button) {
            button.addEventListener('click', function() {
                const target = button.getAttribute('data-nav-target');
                if (target && target.startsWith('/')) {
                    window.location.href = target;
                }
            });
        });
    }

    function formatSourceLabel(raw) {
        if (!raw || raw === 'none' || raw === '-') return '-';
        const SOURCE_MAP = {
            'conntrack+dnsmasq': 'conntrack',
            'dnsmasq-logread': 'dnsmasq',
            'logread-dns': 'logread',
            'logread-proxy': 'proxy',
            'appfilter': 'OAF DPI',
            'appfilter-usage': 'OAF DPI',
            'smartdns': 'smartdns',
            'adguardhome': 'AdGuardHome',
            'mosdns': 'mosdns',
            'openclash': 'openclash',
            'passwall': 'passwall',
            'passwall2': 'passwall2',
            'homeproxy': 'homeproxy',
            'mihomo': 'mihomo',
            'sing-box': 'sing-box',
        };
        if (SOURCE_MAP[raw]) return SOURCE_MAP[raw];
        for (const key of Object.keys(SOURCE_MAP)) {
            if (String(raw).indexOf(key) !== -1) return SOURCE_MAP[key];
        }
        const s = String(raw);
        return s.length > 20 ? s.slice(0, 20) + '...' : s;
    }

    function formatBytes(b) {
        const bytes = Number(b);
        if (!Number.isFinite(bytes) || bytes <= 0) return '0 B';
        const k = 1024;
        const sizes = ['B', 'KB', 'MB', 'GB', 'TB'];
        const i = Math.max(0, Math.min(sizes.length - 1, Math.floor(Math.log(bytes) / Math.log(k))));
        return parseFloat((bytes / Math.pow(k, i)).toFixed(2)) + ' ' + sizes[i];
    }

    function formatUptime(s) {
        const sec = Number(s);
        if (!Number.isFinite(sec) || sec <= 0) return '-';
        const d = Math.floor(sec / 86400);
        const h = Math.floor((sec % 86400) / 3600);
        const m = Math.floor((sec % 3600) / 60);
        return `${d > 0 ? d + '天 ' : ''}${h}小时 ${m}分`;
    }

    function formatSysTime(unixSeconds) {
        const sec = Number(unixSeconds);
        if (!Number.isFinite(sec) || sec <= 0) return '-';
        const d = new Date(sec * 1000);
        return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')} ${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}:${String(d.getSeconds()).padStart(2, '0')}`;
    }

    function setText(id, text) {
        const el = document.getElementById(id);
        if (el) el.textContent = text === undefined || text === null ? '' : String(text);
    }

    /* 本地秒表推进（页面隐藏时跳过 DOM 更新） */
    let sysUptimeGlobal = 0;
    let netUptimeGlobal = 0;
    let sysTimeGlobal = 0;

    setInterval(function() {
        if (sysUptimeGlobal > 0) sysUptimeGlobal += 1;
        if (netUptimeGlobal > 0) netUptimeGlobal += 1;
        if (sysTimeGlobal > 0) sysTimeGlobal += 1;
        if (document.hidden) return;
        if (sysUptimeGlobal > 0) setText('sys-uptime', '在线时间: ' + formatUptime(sysUptimeGlobal));
        if (netUptimeGlobal > 0) setText('network-uptime', formatUptime(netUptimeGlobal));
        if (sysTimeGlobal > 0) setText('sys-time', formatSysTime(sysTimeGlobal));
    }, 1000);

    /* ------------------------------------------------------------------
     * ECharts 本地包保留理由与动态异步懒加载（P3-12）：
     * 1. 保留本地 echarts.min.js 的评估结论：路由器管理面需在断网/纯内网离线场景下完整可用，
     *    不可依赖外部 CDN；OpenWrt SDK (feeds/luci/luci.mk) 直接打包静态资源，不运行前端
     *    Rollup/Webpack Tree-Shaking 构建链，且当前双平滑渐变面积折线图 + 中心高亮环形饼图
     *    + 自定义转义 Tooltip 依赖 zrender Canvas 渲染器、grid/polar 坐标系及 graphic 渐变核心
     *    （占核心体积约 65%），手工裁切压缩产物易引入运行时隐患；路由器 uhttpd/nginx 开启 gzip
     *    与 ?v= 版本缓存后局域网传输仅 ~330KB（<10ms）。
     * 2. 按需异步脚本懒加载：移除 main.htm 阻塞首屏的同步 <script src=".../echarts.min.js">，
     *    首屏 DOM、指标文本、设备列表与首次 /databus 请求零阻塞；仅当“实时流量”或“应用分布”
     *    图表卡片处于可见状态时才单飞动态注入 echarts.min.js（两张图表均被隐藏时 0KB 加载）。
     * ------------------------------------------------------------------ */
    let lineChart = null;
    let donutChart = null;
    let echartsLoadPromise = null;
    let latestDonutData = [];

    function isEchartsReady() {
        return typeof window.echarts !== 'undefined'
            && Boolean(window.echarts)
            && typeof window.echarts.init === 'function';
    }

    function getEchartsScriptSrc() {
        const root = document.getElementById('dashboard-app');
        const raw = root ? String(root.getAttribute('data-echarts-src') || '').trim() : '';
        if (/^\/luci-static\/dashboard\/echarts\.min\.js(\?v=[A-Za-z0-9._-]+)?$/.test(raw)) {
            return raw;
        }
        return '/luci-static/dashboard/echarts.min.js';
    }

    function loadEchartsScript() {
        if (isEchartsReady()) {
            return Promise.resolve(window.echarts);
        }
        if (echartsLoadPromise) {
            return echartsLoadPromise;
        }
        echartsLoadPromise = new Promise(function(resolve) {
            const script = document.createElement('script');
            script.src = getEchartsScriptSrc();
            script.async = true;
            script.defer = true;
            script.onload = function() {
                if (isEchartsReady()) {
                    resolve(window.echarts);
                } else {
                    echartsLoadPromise = null;
                    resolve(null);
                }
            };
            script.onerror = function() {
                echartsLoadPromise = null;
                if (script.parentNode) {
                    script.parentNode.removeChild(script);
                }
                resolve(null);
            };
            (document.head || document.documentElement).appendChild(script);
        });
        return echartsLoadPromise;
    }

    function ensureLineChart() {
        if (lineChart) return lineChart;
        const container = document.getElementById('traffic-line-chart');
        if (!isEchartsReady() || !container) return null;
        lineChart = window.echarts.init(container);
        lineChart.setOption({
            animation: false,
            tooltip: {
                trigger: 'axis',
                backgroundColor: 'rgba(255, 255, 255, 0.95)',
                textStyle: { color: '#1e293b' },
                formatter: function(params) {
                    const list = Array.isArray(params) ? params : [];
                    if (list.length === 0) return '';
                    let html = `<div style="font-weight:bold;margin-bottom:4px;color:#475569;">${escapeHtml(list[0].axisValue)}</div>`;
                    list.forEach(function(item) {
                        const rawColor = String(item.color || '#64748b');
                        const safeColor = /^[#a-zA-Z0-9(),.\s%-]+$/.test(rawColor) ? rawColor : '#64748b';
                        html += `<div style="display:flex;align-items:center;margin-top:2px;"><span style="display:inline-block;margin-right:5px;border-radius:10px;width:9px;height:9px;background-color:${safeColor};"></span><span style="margin-right:12px;color:#64748b;">${escapeHtml(item.seriesName)}:</span><span style="font-family:monospace;font-weight:500;color:#1e293b;">${escapeHtml(formatBytes(item.value))}/s</span></div>`;
                    });
                    return html;
                },
            },
            legend: { show: false },
            grid: { left: '0%', right: '0%', bottom: '0%', top: '4%', containLabel: false },
            xAxis: { type: 'category', boundaryGap: false, data: [], show: false },
            yAxis: { type: 'value', show: false, minInterval: 1024 },
            series: [
                {
                    name: '下载',
                    type: 'line',
                    smooth: true,
                    symbol: 'none',
                    showSymbol: false,
                    symbolSize: 0,
                    lineStyle: { width: 2, color: '#20c7f7' },
                    itemStyle: { color: '#20c7f7' },
                    areaStyle: {
                        color: new window.echarts.graphic.LinearGradient(0, 0, 0, 1, [
                            { offset: 0, color: 'rgba(32, 199, 247, 0.85)' },
                            { offset: 1, color: 'rgba(32, 199, 247, 0.05)' },
                        ]),
                    },
                    data: [],
                },
                {
                    name: '上传',
                    type: 'line',
                    smooth: true,
                    symbol: 'none',
                    showSymbol: false,
                    symbolSize: 0,
                    lineStyle: { width: 2, color: '#553afe' },
                    itemStyle: { color: '#553afe' },
                    areaStyle: {
                        color: new window.echarts.graphic.LinearGradient(0, 0, 0, 1, [
                            { offset: 0, color: 'rgba(85, 58, 254, 0.85)' },
                            { offset: 1, color: 'rgba(85, 58, 254, 0.05)' },
                        ]),
                    },
                    data: [],
                },
            ],
        });
        return lineChart;
    }

    function ensureDonutChart() {
        if (donutChart) return donutChart;
        const container = document.getElementById('app-dist-chart');
        if (!isEchartsReady() || !container) return null;
        donutChart = window.echarts.init(container);
        donutChart.setOption({
            tooltip: {
                trigger: 'item',
                formatter: function(p) {
                    return `${escapeHtml(p && p.name)}: ${escapeHtml(p && p.percent)}%`;
                },
            },
            color: ['#3b82f6', '#10b981', '#f59e0b', '#ec4899', '#8b5cf6', '#cbd5e1'],
            series: [{
                name: '应用分布',
                type: 'pie',
                radius: ['55%', '85%'],
                avoidLabelOverlap: false,
                itemStyle: { borderRadius: 4, borderColor: '#fff', borderWidth: 2 },
                label: { show: false, position: 'center' },
                emphasis: { label: { show: true, fontSize: 18, fontWeight: 'bold', formatter: '{d}%' } },
                labelLine: { show: false },
                data: [],
            }],
        });
        return donutChart;
    }

    function requestLineChartRender() {
        if (isCardHidden('traffic')) return;
        if (isEchartsReady()) {
            const chart = ensureLineChart();
            if (chart) {
                chart.setOption({ xAxis: { data: tD }, series: [{ data: dD }, { data: uD }] });
            }
            return;
        }
        loadEchartsScript().then(function(ec) {
            if (!ec || isCardHidden('traffic')) return;
            const chart = ensureLineChart();
            if (chart) {
                chart.setOption({ xAxis: { data: tD }, series: [{ data: dD }, { data: uD }] });
                chart.resize();
            }
        });
    }

    function requestDonutChartRender() {
        if (isCardHidden('app-dist') || latestDonutData.length === 0) return;
        if (isEchartsReady()) {
            const dChart = ensureDonutChart();
            if (dChart) {
                dChart.setOption({ series: [{ data: latestDonutData }] });
            }
            return;
        }
        loadEchartsScript().then(function(ec) {
            if (!ec || isCardHidden('app-dist') || latestDonutData.length === 0) return;
            const dChart = ensureDonutChart();
            if (dChart) {
                dChart.setOption({ series: [{ data: latestDonutData }] });
                dChart.resize();
            }
        });
    }

    function resizeVisibleCharts() {
        if (lineChart && !isCardHidden('traffic')) lineChart.resize();
        if (donutChart && !isCardHidden('app-dist')) donutChart.resize();
    }

    window.addEventListener('resize', resizeVisibleCharts);

    /* ------------------------------------------------------------------
     * UCI /etc/config/dashboard 布局显隐与设备别名状态管理
     * ------------------------------------------------------------------ */
    let currentConfig = typeof defaultDashboardConfig === 'function'
        ? defaultDashboardConfig()
        : { hidden_cards: [], aliases: {} };
    let configSavePending = false;
    let statusMsgTimer = null;
    let latestDatabus = null;

    function flashConfigMessage(text, isError) {
        const msgEl = document.getElementById('config-status-msg');
        if (!msgEl) return;
        msgEl.textContent = text;
        msgEl.style.color = isError ? '#dc2626' : '#2563eb';
        msgEl.classList.remove('hidden');
        if (statusMsgTimer) clearTimeout(statusMsgTimer);
        statusMsgTimer = setTimeout(function() {
            msgEl.classList.add('hidden');
        }, 2800);
    }

    function isCardHidden(cardId) {
        return currentConfig.hidden_cards.indexOf(cardId) !== -1;
    }

    function updateColSpan(el, fullWidth) {
        if (!el) return;
        el.classList.toggle('lg:col-span-12', Boolean(fullWidth));
        if (el.dataset.defaultSpan === '4') {
            el.classList.toggle('lg:col-span-4', !fullWidth);
        } else if (el.dataset.defaultSpan === '8') {
            el.classList.toggle('lg:col-span-8', !fullWidth);
        }
    }

    function applyCardLayout() {
        CARD_IDS.forEach(function(id) {
            const el = document.querySelector(`[data-card-id="${id}"]`);
            if (el) {
                if (!el.dataset.defaultSpan) {
                    if (el.classList.contains('lg:col-span-4')) el.dataset.defaultSpan = '4';
                    else if (el.classList.contains('lg:col-span-8')) el.dataset.defaultSpan = '8';
                }
                el.classList.toggle('hidden', isCardHidden(id));
            }
        });

        /* 第一排自适应 */
        const netHidden = isCardHidden('network');
        const trafHidden = isCardHidden('traffic');
        const row1 = document.getElementById('dash-row-1');
        if (row1) row1.classList.toggle('hidden', netHidden && trafHidden);
        updateColSpan(document.querySelector('[data-card-id="network"]'), !netHidden && trafHidden);
        updateColSpan(document.querySelector('[data-card-id="traffic"]'), !trafHidden && netHidden);

        /* 第二排自适应 */
        const distHidden = isCardHidden('app-dist');
        const appsHidden = isCardHidden('active-apps');
        const topDomHidden = isCardHidden('top-domains');
        const row2 = document.getElementById('dash-row-2');
        const row2Right = document.getElementById('dash-row-2-right');
        if (row2Right) {
            if (!row2Right.dataset.defaultSpan) row2Right.dataset.defaultSpan = '8';
            const rightAllHidden = appsHidden && topDomHidden;
            row2Right.classList.toggle('hidden', rightAllHidden);
            row2Right.classList.toggle('md:grid-cols-2', !(appsHidden || topDomHidden));
            updateColSpan(row2Right, !rightAllHidden && distHidden);
        }
        updateColSpan(document.querySelector('[data-card-id="app-dist"]'), !distHidden && appsHidden && topDomHidden);
        if (row2) row2.classList.toggle('hidden', distHidden && appsHidden && topDomHidden);

        /* 第三排自适应 */
        const sysHidden = isCardHidden('system');
        const devHidden = isCardHidden('devices');
        const rtHidden = isCardHidden('realtime-domains');
        const row3 = document.getElementById('dash-row-3');
        const row3Right = document.getElementById('dash-row-3-right');
        if (row3Right) {
            if (!row3Right.dataset.defaultSpan) row3Right.dataset.defaultSpan = '8';
            const right3AllHidden = devHidden && rtHidden;
            row3Right.classList.toggle('hidden', right3AllHidden);
            row3Right.classList.toggle('lg:grid-cols-2', !(devHidden || rtHidden));
            row3Right.classList.toggle('lg:grid-cols-1', devHidden !== rtHidden);
            updateColSpan(row3Right, !right3AllHidden && sysHidden);
        }
        updateColSpan(document.querySelector('[data-card-id="system"]'), !sysHidden && devHidden && rtHidden);
        if (row3) row3.classList.toggle('hidden', sysHidden && devHidden && rtHidden);

        renderCardVisibilityChips();
        if (latestDatabus) {
            if (!trafHidden) requestLineChartRender();
            if (!distHidden && latestDonutData.length > 0) requestDonutChartRender();
        }
        setTimeout(resizeVisibleCharts, 30);
    }

    function renderCardVisibilityChips() {
        const box = document.getElementById('card-visibility-chips');
        if (!box) return;
        box.innerHTML = CARD_IDS.map(function(id) {
            const hidden = isCardHidden(id);
            const label = CARD_LABELS[id] || id;
            const stateMark = hidden ? '已隐藏' : '显示中';
            return `<button type="button" data-toggle-card="${escapeHtml(id)}" class="dash-card-chip ${hidden ? 'is-hidden' : ''}"><span>${escapeHtml(label)}</span><span class="text-[10px]">(${escapeHtml(stateMark)})</span></button>`;
        }).join('');
    }

    async function handleToggleCard(cardId) {
        if (CARD_IDS.indexOf(cardId) === -1) return;
        const nextHidden = currentConfig.hidden_cards.slice();
        const idx = nextHidden.indexOf(cardId);
        if (idx === -1) {
            nextHidden.push(cardId);
        } else {
            nextHidden.splice(idx, 1);
        }
        currentConfig.hidden_cards = nextHidden;
        applyCardLayout();

        configSavePending = true;
        try {
            const saved = await postDashboardConfig({
                action: 'set_cards',
                hidden_cards: nextHidden,
            });
            if (saved && typeof normalizeDashboardConfig === 'function') {
                currentConfig = normalizeDashboardConfig(saved);
                applyCardLayout();
            }
            flashConfigMessage('卡片布局已保存', false);
        } catch (err) {
            flashConfigMessage('保存布局失败: ' + err.message, true);
        } finally {
            configSavePending = false;
        }
    }

    async function handleResetDefaultLayout() {
        currentConfig.hidden_cards = [];
        applyCardLayout();

        configSavePending = true;
        try {
            const saved = await postDashboardConfig({ action: 'reset_layout' });
            if (saved && typeof normalizeDashboardConfig === 'function') {
                currentConfig = normalizeDashboardConfig(saved);
                applyCardLayout();
            }
            flashConfigMessage('已恢复默认卡片布局', false);
        } catch (err) {
            flashConfigMessage('恢复默认布局失败: ' + err.message, true);
        } finally {
            configSavePending = false;
        }
    }

    /* 设备别名内联编辑 */
    let editingAliasMac = '';

    function openAliasEditor(mac, currentAlias, hostname) {
        const box = document.getElementById('device-alias-editor');
        const macLabel = document.getElementById('alias-editor-mac');
        const input = document.getElementById('alias-editor-input');
        if (!box || !input || !mac) return;
        editingAliasMac = mac;
        if (macLabel) {
            macLabel.textContent = hostname ? `${mac} (${hostname})` : mac;
        }
        input.value = currentAlias || '';
        box.classList.remove('hidden');
        input.focus();
    }

    function closeAliasEditor() {
        editingAliasMac = '';
        const box = document.getElementById('device-alias-editor');
        if (box) box.classList.add('hidden');
    }

    async function submitAliasChange(aliasValue) {
        const mac = editingAliasMac;
        if (!mac) return;
        const cleanAlias = String(aliasValue || '').trim().slice(0, 64);

        configSavePending = true;
        try {
            const saved = await postDashboardConfig({
                action: 'set_alias',
                mac: mac,
                alias: cleanAlias,
            });
            if (saved && typeof normalizeDashboardConfig === 'function') {
                currentConfig = normalizeDashboardConfig(saved);
            } else if (cleanAlias) {
                currentConfig.aliases[mac] = cleanAlias;
            } else {
                delete currentConfig.aliases[mac];
            }
            closeAliasEditor();
            if (latestDatabus) {
                renderDevicesSection(latestDatabus, true);
            }
            flashConfigMessage(cleanAlias ? '设备别名已保存' : '设备别名已清除', false);
        } catch (err) {
            flashConfigMessage('保存设备别名失败: ' + err.message, true);
        } finally {
            configSavePending = false;
        }
    }

    function initToolbarAndConfigEvents() {
        const togglePanelBtn = document.getElementById('btn-toggle-card-panel');
        const panel = document.getElementById('card-visibility-panel');
        if (togglePanelBtn && panel) {
            togglePanelBtn.addEventListener('click', function() {
                panel.classList.toggle('hidden');
            });
        }

        const chipsContainer = document.getElementById('card-visibility-chips');
        if (chipsContainer) {
            chipsContainer.addEventListener('click', function(e) {
                const btn = e.target && e.target.closest ? e.target.closest('[data-toggle-card]') : null;
                if (!btn) return;
                const cardId = btn.getAttribute('data-toggle-card');
                if (cardId) handleToggleCard(cardId);
            });
        }

        const resetBtn = document.getElementById('btn-reset-layout');
        if (resetBtn) {
            resetBtn.addEventListener('click', function() {
                handleResetDefaultLayout();
            });
        }

        const devList = document.getElementById('devices-list');
        if (devList) {
            devList.addEventListener('click', function(e) {
                const btn = e.target && e.target.closest ? e.target.closest('[data-edit-mac]') : null;
                if (!btn) return;
                openAliasEditor(
                    btn.getAttribute('data-edit-mac') || '',
                    btn.getAttribute('data-edit-alias') || '',
                    btn.getAttribute('data-edit-hostname') || ''
                );
            });
        }

        const cancelBtn = document.getElementById('btn-alias-cancel');
        const saveBtn = document.getElementById('btn-alias-save');
        const clearBtn = document.getElementById('btn-alias-clear');
        const aliasInput = document.getElementById('alias-editor-input');

        if (cancelBtn) cancelBtn.addEventListener('click', closeAliasEditor);
        if (saveBtn && aliasInput) {
            saveBtn.addEventListener('click', function() {
                submitAliasChange(aliasInput.value);
            });
        }
        if (clearBtn) {
            clearBtn.addEventListener('click', function() {
                submitAliasChange('');
            });
        }
        if (aliasInput) {
            aliasInput.addEventListener('keydown', function(e) {
                if (e.key === 'Enter') {
                    e.preventDefault();
                    submitAliasChange(aliasInput.value);
                } else if (e.key === 'Escape') {
                    closeAliasEditor();
                }
            });
        }

        renderCardVisibilityChips();
    }

    /* ------------------------------------------------------------------
     * 各面板渲染逻辑（统一由单次 /databus 数据驱动，所有不可信字段均转义）
     * ------------------------------------------------------------------ */
    const REASON_TRANSLATIONS = {
        'default-route': '默认路由就绪',
        'no-default-route': '无默认路由',
        'probe-ok': '连接正常',
        'online': '已联网',
        'offline': '已断网',
        'lua-fallback': '降级数据（core 未运行）',
    };

    function renderNetworkSection(databus) {
        const status = (databus && databus.status) || {};
        const network = (databus && databus.network_status) || {};
        const lan = network.lan || {};
        const wan = network.wan || {};
        const online = Boolean(status.online);
        const internet = status.internet || (online ? 'up' : 'down');
        const isUp = internet === 'up' || online;

        setText('wan-ip', wan.ip || '-');
        setText('lan-ip', lan.ip || '-');
        setText('gateway', wan.gateway || '-');
        setText('internet-status-text', isUp ? (wan.ip ? '已联网' : '网关就绪') : '未联网');

        const rawReason = String(status.online_reason || network.online_reason || '');
        const reasonLabel = rawReason
            ? (REASON_TRANSLATIONS[rawReason.toLowerCase()] || rawReason)
            : '-';
        setText('internet-status-desc', reasonLabel);

        const connCount = toSafeCount(status.conn_count !== undefined ? status.conn_count : status.connCount);
        setText('summary-connections', connCount);

        const dnsList = Array.isArray(wan.dns) && wan.dns.length > 0
            ? wan.dns
            : (Array.isArray(lan.dns) ? lan.dns : []);
        setText('dns-servers', dnsList.length > 0 ? dnsList.join(' ') : '-');

        netUptimeGlobal = Math.max(0, Number(network.network_uptime_raw || network.uptime_raw) || 0);
        setText('network-uptime', formatUptime(netUptimeGlobal));

        const dot = document.getElementById('wan-status-dot');
        if (dot) dot.classList.toggle('hidden', !isUp);
    }

    function renderSystemSection(databus) {
        const sys = (databus && databus.system_status) || null;
        if (!sys) return;

        setText('sys-model', sys.model || '-');
        setText('sys-firmware', sys.firmware || '-');

        sysUptimeGlobal = Math.max(0, Number(sys.uptime_raw) || 0);
        setText('sys-uptime', '在线时间: ' + formatUptime(sysUptimeGlobal));

        sysTimeGlobal = Math.max(0, Number(sys.systime_raw) || 0);
        setText('sys-time', formatSysTime(sysTimeGlobal));

        const cpuPct = Math.max(0, Math.min(100, Math.round(Number(sys.cpuUsage) || 0)));
        setText('cpu-text', cpuPct + '%');
        const cpuBar = document.getElementById('cpu-bar');
        if (cpuBar) cpuBar.style.width = cpuPct + '%';

        /* 温度：读取 thermal/hwmon，无热传感器时明确隐藏温度行 */
        const tempRow = document.getElementById('cpu-temp-row');
        const tempNum = Number(sys.temp);
        const hasTemp = sys.has_temp === true || (sys.has_temp !== false && Number.isFinite(tempNum) && tempNum > 0 && tempNum < 150);
        if (tempRow) {
            tempRow.classList.toggle('hidden', !hasTemp);
        }
        if (hasTemp && Number.isFinite(tempNum)) {
            const formattedTemp = tempNum.toFixed(1).replace(/\.0$/, '') + ' °C';
            setText('cpu-temp', formattedTemp);
            const tb = document.getElementById('temp-bar');
            if (tb) {
                tb.style.width = Math.max(0, Math.min(100, tempNum)) + '%';
                tb.className = `h-1.5 rounded-full transition-all duration-500 ${tempNum > 75 ? 'bg-red-500' : (tempNum > 55 ? 'bg-orange-500' : 'bg-green-500')}`;
            }
        }

        const memPct = Math.max(0, Math.min(100, Math.round(Number(sys.memUsage) || 0)));
        setText('mem-text', memPct + '%');
        const mb = document.getElementById('mem-bar');
        if (mb) {
            mb.style.width = memPct + '%';
            mb.className = `h-1.5 rounded-full transition-all duration-500 ${memPct > 85 ? 'bg-red-500' : 'bg-green-500'}`;
        }
    }

    let tD = [];
    let dD = [];
    let uD = [];
    let trafficState = null;

    function renderTrafficSection(databus) {
        const tr = (databus && databus.interface_traffic) || null;
        if (!tr) return;

        const now = Date.now();
        let uS = 0;
        let dS = 0;
        const hist = tr.history || {};
        const slots = Number(hist.slots) || 80;
        const items = Array.isArray(hist.items) ? hist.items : [];

        if (items.length > 0) {
            let padded = items.slice();
            while (padded.length < slots) {
                padded = [{ downloadSpeed: 0, uploadSpeed: 0, startTime: 0, endTime: 0 }].concat(padded);
            }
            const last = padded[padded.length - 1] || {};
            dS = Math.max(0, Number(last.downloadSpeed) || 0);
            uS = Math.max(0, Number(last.uploadSpeed) || 0);
            tD = padded.map(function(it) {
                const t = Number(it.endTime) || 0;
                if (t <= 0) return '';
                const dt = new Date(t * 1000);
                const pad = function(x) { return String(x).padStart(2, '0'); };
                return `${pad(dt.getHours())}:${pad(dt.getMinutes())}:${pad(dt.getSeconds())}`;
            });
            dD = padded.map(function(it) { return Math.max(0, Number(it.downloadSpeed) || 0); });
            uD = padded.map(function(it) { return Math.max(0, Number(it.uploadSpeed) || 0); });
        } else if (typeof deriveTrafficSnapshot === 'function') {
            const sample = deriveTrafficSnapshot(tr, trafficState, now);
            trafficState = sample.nextState;
            uS = Math.max(0, Number(sample.txRate) || 0);
            dS = Math.max(0, Number(sample.rxRate) || 0);
            const tm = new Date().toTimeString().split(' ')[0];
            if (tD.length > 0 && tD[tD.length - 1] === tm) {
                dD[dD.length - 1] = dS;
                uD[uD.length - 1] = uS;
            } else {
                tD.push(tm);
                dD.push(dS);
                uD.push(uS);
                if (tD.length > 20) {
                    tD.shift();
                    dD.shift();
                    uD.shift();
                }
            }
        }

        if (!isCardHidden('traffic')) {
            requestLineChartRender();
        }

        const fmtTx = formatBytes(tr.tx_bytes).split(' ');
        const fmtRx = formatBytes(tr.rx_bytes).split(' ');
        setText('summary-tx', fmtTx[0]);
        setText('summary-tx-unit', fmtTx[1] || 'B');
        setText('summary-rx', fmtRx[0]);
        setText('summary-rx-unit', fmtRx[1] || 'B');
        setText('total-up', formatBytes(uS) + '/s');
        setText('total-down', formatBytes(dS) + '/s');
    }

    /* 单设备速率状态基线（仅在收到新计数器采样时推进） */
    let deviceRateState = null;
    let lastRateResult = { available: false, source: '', reason: 'unavailable', rates: {} };

    function renderDevicesSection(databus, skipRateAdvance) {
        let devs = [];
        if (databus && databus.devices && Array.isArray(databus.devices.list)) {
            devs = databus.devices.list.map(function(item) {
                const copy = Object.assign({}, item);
                const mac = copy.mac || '';
                const localAlias = mac && currentConfig.aliases ? (currentConfig.aliases[mac] || '') : '';
                if (localAlias) {
                    copy.alias = localAlias;
                    copy.name = localAlias;
                } else if (!copy.alias) {
                    copy.name = copy.hostname || copy.name || '';
                }
                return copy;
            });
        } else if (databus && databus.raw_device_sources && typeof mergeDevices === 'function') {
            devs = mergeDevices(databus.raw_device_sources, currentConfig.aliases);
        }

        if (!skipRateAdvance && typeof computeDeviceRates === 'function') {
            const res = computeDeviceRates(databus && databus.device_traffic, deviceRateState, Date.now());
            deviceRateState = res.nextState;
            lastRateResult = res;
        }

        const rateBadge = document.getElementById('device-rate-badge');
        if (rateBadge) {
            if (lastRateResult && lastRateResult.available) {
                const srcLabel = lastRateResult.source === 'nlbwmon' ? '速率: nlbwmon' : '速率: dashboard_acct';
                rateBadge.textContent = srcLabel;
                rateBadge.className = 'dash-badge dash-badge-green';
                rateBadge.title = '单设备实时速率由前端计数器差值计算';
            } else {
                rateBadge.textContent = '单设备速率不可用';
                rateBadge.className = 'dash-badge dash-badge-amber';
                rateBadge.title = (databus && databus.device_traffic && databus.device_traffic.message)
                    || '未安装 nlbwmon 且未配置 nftables inet dashboard_acct 命名计数器';
            }
        }

        const activeCount = devs.filter(function(d) { return Boolean(d && d.active); }).length;
        setText('active-device-count', activeCount);
        setText('summary-devices', activeCount);

        const gatewayIp = String(
            (databus && databus.network_status && databus.network_status.wan && databus.network_status.wan.gateway) || ''
        ).trim();

        const listEl = document.getElementById('devices-list');
        if (!listEl) return;

        if (devs.length === 0) {
            listEl.innerHTML = '<div class="text-center text-gray-400 text-xs mt-4">暂无在线设备数据</div>';
            return;
        }

        const ALLOWED_DEVICE_ICONS = {
            'mobile': 'smartphone',
            'router': 'router',
            'tv': 'tv',
            'laptop': 'laptop',
        };

        listEl.innerHTML = devs.map(function(d) {
            const devType = typeof classifyDevice === 'function' ? classifyDevice(d, gatewayIp) : 'laptop';
            const iconName = ALLOWED_DEVICE_ICONS[devType] || 'laptop';
            const displayName = escapeHtml(d.name || d.ip || d.mac || '-');
            const safeIp = escapeHtml(d.ip || '-');
            const safeMac = escapeHtml(d.mac || '');
            const safeAlias = escapeHtml(d.alias || '');
            const safeHost = escapeHtml(d.hostname || '');

            const aliasTag = d.alias
                ? `<span class="dash-badge dash-badge-blue" title="${safeHost ? 'DHCP: ' + safeHost : safeMac}">别名</span>`
                : '';

            let wifiTag = '';
            if (d.wifi && d.wifi.signal !== null && d.wifi.signal !== undefined && Number.isFinite(Number(d.wifi.signal))) {
                const sig = Math.round(Number(d.wifi.signal));
                wifiTag = `<span class="dash-badge dash-badge-gray" title="${escapeHtml(d.wifi.ifname || 'WiFi')}">WiFi ${escapeHtml(String(sig))} dBm</span>`;
            }

            let rateHtml = '';
            if (!lastRateResult || !lastRateResult.available) {
                rateHtml = '<span class="text-[10px] text-gray-400">速率不可用</span>';
            } else {
                const rate = typeof lookupDeviceRate === 'function' ? lookupDeviceRate(lastRateResult, d) : null;
                if (rate && rate.valid) {
                    rateHtml = `<div class="text-[10px] font-mono text-gray-600 text-right"><div>↓ ${escapeHtml(formatBytes(rate.rx_rate))}/s</div><div>↑ ${escapeHtml(formatBytes(rate.tx_rate))}/s</div></div>`;
                } else {
                    rateHtml = '<span class="text-[10px] text-gray-400">采样基线中</span>';
                }
            }

            const editBtn = d.mac
                ? `<button type="button" class="dash-icon-btn" data-edit-mac="${safeMac}" data-edit-alias="${safeAlias}" data-edit-hostname="${safeHost}" title="修改设备别名"><i data-lucide="pencil" class="w-3.5 h-3.5"></i></button>`
                : '';

            return `
            <div class="flex items-center justify-between p-2 hover:bg-gray-50 rounded-lg gap-2">
                <div class="flex items-center space-x-2 min-w-0 flex-1">
                    <div class="${d.active ? 'text-blue-500' : 'text-gray-300'} shrink-0"><i data-lucide="${iconName}" class="w-4 h-4"></i></div>
                    <div class="min-w-0 flex-1">
                        <div class="flex items-center gap-1 flex-wrap">
                            <span class="text-xs font-medium truncate ${d.active ? 'text-gray-800' : 'text-gray-400'}">${displayName}</span>
                            ${aliasTag}
                            ${wifiTag}
                        </div>
                        <div class="text-[10px] text-gray-400 font-mono truncate">${safeIp}${safeMac ? ' · ' + safeMac : ''}</div>
                    </div>
                </div>
                <div class="flex items-center gap-1 shrink-0">
                    ${rateHtml}
                    ${editBtn}
                </div>
            </div>`;
        }).join('');

        refreshLucideIcons();
    }

    const APP_ICON_MAP = {
        '12306': '10018', '1688': '4052', '17173游戏': '2070', '1905电影': '3100', '1号店': '4008',
        '2345': '8010', '2345游戏': '2085', '360文库': '8144', '37网游': '2071', '4366页游': '2077',
        '4399游戏': '2068', '51游戏': '2075', '58同城': '10014', '7k7k游戏': '2069', '9377游戏': '2067',
        '阿里云盘': '7032', '艾米直播': '3117', '爱卡汽车': '8031', '爱奇艺': '3004', '爱企查': '8142',
        '安徽电视台': '3107', '安居客': '10012', '百度': '8001', '百度贴吧': '8145', '百度文库': '8143',
        '百度页游': '2078', '百度游戏': '2076', '百度知道': '8146', '百度直播': '3085', '保卫萝卜4': '2042',
        '爆米花视频': '3111', '北京银行': '14013', '必应': '8090', '哔哩哔哩': '3014', '缤客': '8044',
        '波波视频': '3028', '播聊': '3019', '唱吧': '5010', '唱鸭': '3126', '传奇页游': '2084',
        '大街网': '6012', '当当网': '4007', '地下城与勇士': '2109', '嘀哩嘀哩': '3124', '第五人格': '2014',
        '第一财经': '8036', '第一视频': '3112', '叮咚买菜': '4013', '钉钉': '1006', '动漫之家': '10015',
        '抖音': '3001', '抖音商城': '4055', '斗米': '6007', '斗鱼': '3006', '豆瓣': '10004',
        '豆瓣电影': '3101', '豆瓣FM': '5009', '豆丁': '8041', '度小视': '3086', '多闪': '1010',
        '饿了么': '10034', '翻咔': '3116', '房天下': '10013', '飞书': '1019', '飞猪': '10017',
        '风行视频': '3026', '凤凰网': '8005', '赶集网': '6004', '谷歌': '8079', '光明网': '8132',
        '光遇': '2041', '国际在线': '8135', '国美': '4040', '哈利波特': '2040', '韩剧TV': '3021',
        '好省': '4018', '和讯': '8035', '红警OL': '2039', '虎扑体育': '8066', '虎牙直播': '3008',
        '花椒直播': '3011', '华数TV': '3089', '华为官网': '8111', '华为商城': '8108', '华为云': '7011',
        '欢乐斗地主': '2005', '皇室战争': '2016', '坚果云': '7009', '建设银行': '14001', '江苏卫视': '3104',
        '交通银行': '14004', '京东': '4002', '京东钱包': '10003', '晶核': '2057', '竞彩网': '8094',
        '酒仙网': '4041', '开心消消乐': '2010', '看准': '6008', '考拉海购': '4024', '酷6网': '3113',
        '酷狗短酷': '3029', '酷狗音乐': '5003', '酷狗直播': '3030', '酷米网': '3125', '酷我音乐': '5004',
        '狂野飙车': '2011', '拉勾网': '6011', '蓝奏云': '7010', '懒人听书': '5012', '狼人杀': '2019',
        '乐逗游戏': '2080', '乐嗨秀场': '3120', '乐视视频': '3110', '梨视频': '3121', '荔枝网': '3105',
        '恋与深空': '2099', '链家': '10006', '猎聘': '6003', '领英': '6006', '六间房': '3084',
        '龙珠直播': '3102', '炉石传说': '2017', '驴妈妈': '8027', '率土之滨': '2012', '马蜂窝': '10019',
        '芒果tv': '3016', '猫和老鼠': '2053', '猫扑': '8046', '美团': '10035', '梦幻西游': '2006',
        '梦想城镇': '2107', '咪咕视频': '3020', '迷你世界': '2028', '明日之后': '2007', '蘑菇街': '4005',
        '陌陌': '1004', '南瓜电影': '3094', '农业银行': '14002', '派派': '1011', '跑跑卡丁车': '2009',
        '拼多多': '4004', '平安银行': '14011', '苹果官网': '8112', '朴朴超市': '4009', '浦发银行': '14008',
        '企鹅电竞': '3027', '汽车之家': '10016', '千千音乐': '5006', '前程无忧': '6001', '穷游网': '8026',
        '求是网': '8137', '全景网': '8037', '人民网': '8006', '人民银行': '14012', '人人视频': '3022',
        '三角洲&穿越火线': '2056', '山东电视台': '3106', '上海银行': '14010', '什么值得买': '4019', '神都夜行录': '2034',
        '识货': '4023', '搜狗拼音': '10022', '搜狐': '8003', '搜狐视频': '3018', '搜视网': '3115',
        '苏宁易购': '4006', '太平洋电脑': '8104', '太平洋汽车': '8029', '坦克世界': '2083', '探探': '1009',
        '淘宝': '4001', '腾讯加速器': '2051', '腾讯微云': '7008', '腾讯智影': '8100', '体育彩票': '8039',
        '天涯明月刀': '2025', '天涯社区': '8020', '天眼查': '10007', '天翼云盘': '7007', '同城急聘': '6005',
        '途牛': '10020', '王者荣耀': '2001', '王者荣耀更新': '7006', '网易': '8004', '网易严选': '4022',
        '网易云音乐': '5001', '微博': '1003', '微店': '4015', '微信': '1002', '唯品会': '4003',
        '我的世界': '2015', '我叫MT4': '2033', '我秀': '3118', '西瓜视频': '3017', '喜马拉雅': '5005',
        '虾米音乐': '5007', '闲鱼': '4012', '向日葵': '7030', '潇湘书院': '8064', '小爱音箱': '10021',
        '小爱音响': '10021', '小度互娱': '3109', '小黑盒': '2059', '小红书': '3010', '小米官网': '8098',
        '小米有品': '4014', '小森生活': '2020', '小象优品': '4026', '小镇大厨': '2106', '新华网': '8133',
        '新浪': '8002', '新浪彩票': '8093', '新浪视频': '3114', '新浪体育': '8096', '兴业银行': '14007',
        '迅游加速器': '2054', '亚马逊': '4053', '央视频': '3023', '央视网': '8134', '一刀传世': '2013',
        '一刻短剧': '3119', '伊对': '1008', '宜家家居': '4025', '易车网': '8030', '音悦台': '5008',
        '银联在线': '14014', '应届生求职': '6009', '英雄联盟手游': '2027', '萤石云': '10010', '映客直播': '3012',
        '优酷': '3024', '邮政储蓄': '14006', '游民星空': '2072', '游侠网': '2073', '有道词典': '10008',
        '元梦之星': '2100', '原神': '2023', '云原神': '2111', '战舰世界': '2082', '掌阅': '10011',
        '招商银行': '14005', '折800': '4016', '浙江卫视': '3103', '支付宝': '1005', '知乎': '10005',
        '知网': '8077', '智联招聘': '6002', '中彩网': '8038', '中国电信': '8107', '中国福利彩': '8092',
        '中国联通': '8106', '中国移动': '8105', '中国银行': '14003', '中华网': '8008', '中华英才网': '6010',
        '中经网': '8136', '中青网': '8138', '中信银行': '14009', '转转': '4021', '最右': '3025',
        'alipay': '1005', 'aliyundrive': '7032', 'apple': '8112', 'AppStore': '7002', 'baidu': '8001',
        'BBC': '8099', 'bilibili': '3014', 'bing': '8090', 'biubiu加速器': '2055', 'boss直聘': '6013',
        'cctv': '3023', 'cctv5': '8065', 'dingtalk': '1006', 'DJ嗨嗨网': '3123', 'douban': '10004',
        'douyin': '3001', 'douyu': '3006', 'eleme': '10034', 'feishu': '1019', 'ftp文件传输': '11002',
        'genshin': '2023', 'gitee': '8089', 'github': '8087', 'google': '8079', 'hao123': '8009',
        'hao123小游戏': '2081', 'hao123页游': '2079', 'hao123游戏': '2074', 'honor of kings': '2001',
        'honorofkings': '2001', 'huya': '3008', 'iqiyi': '3004', 'IT之家': '8103', 'jd': '4002',
        'kugou': '5003', 'Lazada': '4054', 'meituan': '10035', 'mgtv': '3016', 'microsoft': '7020',
        'miui': '8123', 'netease music': '5001', 'neteasemusic': '5001', 'netflix': '3024', 'pinduoduo': '4004',
        'qq': '1001', 'QQ飞车': '2008', 'QQ音乐': '5002', 'qqmusic': '5002', 'samba共享': '11001',
        'Soul': '1007', 'SSH': '11003', 'sunlogin': '7030', 'taobao': '4001', 'teamviewer': '7031',
        'TeamViewer': '7031', 'tiktok': '3001', 'uu加速器': '2050', 'vimeo': '3098', 'vivo官网': '8110',
        'vivo应用商店': '7005', 'wechat': '1002', 'weibo': '1003', 'windows更新': '7020', 'xiaohongshu': '3010',
        'xiaomi': '8123', 'xigua': '3017', 'youku': '3024', 'youtube': '3023', 'zhihu': '10005',
    };

    function resolveAppIcon(app) {
        if (!app) return null;
        if (app.icon && !String(app.icon).endsWith('default.png')) {
            const direct = safeIconUrl(app.icon);
            if (direct) return direct;
        }
        const rawName = String(app.name || '').trim();
        if (!rawName) return null;
        const nameLower = rawName.toLowerCase();
        if (APP_ICON_MAP[nameLower]) return safeIconUrl('/luci-static/resources/app_icons/' + APP_ICON_MAP[nameLower] + '.png');
        if (APP_ICON_MAP[rawName]) return safeIconUrl('/luci-static/resources/app_icons/' + APP_ICON_MAP[rawName] + '.png');
        for (const [key, id] of Object.entries(APP_ICON_MAP)) {
            if (nameLower.includes(key) || key.includes(nameLower)) {
                return safeIconUrl('/luci-static/resources/app_icons/' + id + '.png');
            }
        }
        return null;
    }

    function setSubnote(id, text) {
        const el = document.getElementById(id);
        if (!el) return;
        if (text) {
            el.textContent = text;
            el.classList.remove('hidden');
        } else {
            el.textContent = '';
            el.classList.add('hidden');
        }
    }

    function renderOafAndDomainsAndApps(databus) {
        const oafStatus = (databus && databus.oaf_status) || {};
        const oafInstalled = oafStatus.installed === true;
        const oafRunning = oafStatus.running === true;
        const oafDegraded = !oafRunning;

        /* 顶部 OAF 降级横幅提示 */
        const banner = document.getElementById('oaf-degraded-banner');
        if (banner) {
            if (oafDegraded && oafStatus.message) {
                banner.textContent = oafStatus.message;
                banner.classList.remove('hidden');
            } else if (!oafInstalled && databus && databus.oaf_status) {
                banner.textContent = '未安装 OpenAppFilter (OAF)，应用与域名统计处于 DNS/连接降级模式';
                banner.classList.remove('hidden');
            } else {
                banner.classList.add('hidden');
            }
        }

        /* 域名列表渲染（过滤非法 token + 全量 HTML 转义 + 明确降级提示） */
        const domainsObj = Object.assign({}, (databus && databus.domains) || {});
        const rtUrlsObj = (databus && databus.realtime_urls) || {};
        if ((!Array.isArray(domainsObj.realtime) || domainsObj.realtime.length === 0) && Array.isArray(rtUrlsObj.list) && rtUrlsObj.list.length > 0) {
            domainsObj.realtime = rtUrlsObj.list.map(function(item) {
                return { domain: item.domain, count: toSafeCount(item.count !== undefined ? item.count : item.hits) };
            });
            domainsObj.realtime_source = domainsObj.realtime_source || rtUrlsObj.source || '';
        }
        if ((!Array.isArray(domainsObj.realtime) || domainsObj.realtime.length === 0) && Array.isArray(domainsObj.recent) && domainsObj.recent.length > 0) {
            domainsObj.realtime = domainsObj.recent;
            domainsObj.realtime_source = domainsObj.realtime_source || domainsObj.source || '';
        }

        const topList = typeof filterDomainRows === 'function' ? filterDomainRows(domainsObj.top) : [];
        const rtList = typeof filterDomainRows === 'function' ? filterDomainRows(domainsObj.realtime) : [];

        setText('domain-source', formatSourceLabel(domainsObj.source));
        setText('realtime-domain-source', formatSourceLabel(domainsObj.realtime_source || rtUrlsObj.source));

        setSubnote('top-domains-degraded', !oafInstalled
            ? (topList.length > 0 ? '未装 OAF · 当前使用 DNS 查询日志降级统计' : (domainsObj.degraded_message || '未安装 OAF 且无可用 DNS 查询日志'))
            : (!oafRunning ? 'OAF 未运行 · DNS 日志降级' : ''));

        setSubnote('realtime-domains-degraded', !oafInstalled
            ? (rtList.length > 0 ? '未装 OAF · 当前使用连接跟踪/DNS 映射降级追踪' : (rtUrlsObj.degraded_message || '未安装 OAF 且无连接跟踪域名映射'))
            : (!oafRunning ? 'OAF 未运行 · 连接跟踪降级' : ''));

        const topContainer = document.getElementById('top-domains-list');
        if (topContainer) {
            const maxTopCount = topList.reduce(function(max, item) { return Math.max(max, toSafeCount(item.count)); }, 0);
            if (topList.length > 0) {
                topContainer.innerHTML = topList.slice(0, 10).map(function(item) {
                    const count = toSafeCount(item.count);
                    const pct = maxTopCount > 0 ? Math.max(0, Math.min(100, (count / maxTopCount) * 100)).toFixed(1) : '0.0';
                    const safeDomain = escapeHtml(item.domain);
                    return `
                    <div class="mb-3 px-1 group cursor-default">
                        <div class="flex justify-between text-xs mb-1.5">
                            <span class="text-gray-600 truncate max-w-[75%] font-mono group-hover:text-blue-600 transition-colors" title="${safeDomain}">${safeDomain}</span>
                            <span class="text-gray-800 font-medium">${count}</span>
                        </div>
                        <div class="w-full bg-gray-100 rounded-full h-1.5 overflow-hidden">
                            <div class="bg-blue-400 h-full rounded-full transition-all duration-700" style="width: ${pct}%"></div>
                        </div>
                    </div>`;
                }).join('');
            } else {
                const emptyTopMsg = !oafInstalled
                    ? '未安装 OAF 且暂无可用 DNS 查询日志（热门域名不可用）'
                    : '暂无热门域名数据';
                topContainer.innerHTML = `<div class="text-center text-gray-400 text-xs mt-4">${escapeHtml(emptyTopMsg)}</div>`;
            }
        }

        const rtContainer = document.getElementById('recent-domains-list');
        if (rtContainer) {
            if (rtList.length > 0) {
                rtContainer.innerHTML = rtList.slice(0, 25).map(function(item) {
                    const safeDomain = escapeHtml(item.domain);
                    const count = toSafeCount(item.count);
                    return `
                    <div class="flex items-center justify-between px-2 py-1.5 hover:bg-teal-50 rounded-md group transition-colors">
                        <div class="flex items-center space-x-2 truncate">
                            <div class="w-1.5 h-1.5 rounded-full bg-gray-300 group-hover:bg-teal-400"></div>
                            <div class="text-[11px] text-gray-600 truncate font-mono" title="${safeDomain}">${safeDomain}</div>
                        </div>
                        <div class="text-[10px] text-gray-400 font-mono">${count}</div>
                    </div>`;
                }).join('');
            } else {
                const emptyRtMsg = !oafInstalled
                    ? '未安装 OAF 且暂无连接跟踪域名映射（实时域名不可用）'
                    : '暂无实时域名数据';
                rtContainer.innerHTML = `<div class="text-center text-gray-400 text-xs mt-4">${escapeHtml(emptyRtMsg)}</div>`;
            }
        }

        /* 活跃应用与应用分布饼图渲染 */
        const appState = typeof pickActiveAppState === 'function'
            ? pickActiveAppState(databus, null)
            : { apps: [], classStats: [], available: false };
        const apps = Array.isArray(appState.apps) ? appState.apps : [];
        const classStats = Array.isArray(appState.classStats) ? appState.classStats : [];

        setSubnote('active-apps-degraded', !oafInstalled
            ? (apps.length > 0 ? '未装 OAF · 基于特征库域名启发式识别' : '未安装 OAF 且无特征域名命中')
            : (!oafRunning ? 'OAF 未运行 · 域名启发式识别' : ''));

        const distBadge = document.getElementById('app-dist-badge');
        if (distBadge) {
            if (oafRunning) {
                distBadge.textContent = 'OAF DPI';
                distBadge.className = 'dash-badge dash-badge-green';
                distBadge.classList.remove('hidden');
            } else if (!oafInstalled) {
                distBadge.textContent = apps.length > 0 ? 'DNS降级' : 'OAF未安装';
                distBadge.className = 'dash-badge dash-badge-amber';
                distBadge.classList.remove('hidden');
            } else {
                distBadge.textContent = 'OAF未运行';
                distBadge.className = 'dash-badge dash-badge-amber';
                distBadge.classList.remove('hidden');
            }
        }

        const appsContainer = document.getElementById('active-apps-container');
        if (appsContainer) {
            if (apps.length > 0) {
                setText('app-count', apps.length);
                appsContainer.innerHTML = apps.slice(0, 12).map(function(app) {
                    const rawName = String((app && app.name) || '未知');
                    const safeName = escapeHtml(rawName);
                    const firstGlyph = Array.from(rawName.trim())[0] || '?';
                    const safeFirst = escapeHtml(firstGlyph);
                    const iconUrl = resolveAppIcon(app);
                    const iconHtml = iconUrl
                        ? `<img src="${escapeHtml(iconUrl)}" data-app-icon="1" class="w-10 h-10 rounded-[12px] shadow-sm" alt="${safeName}"><span class="text-white text-lg font-bold hidden">${safeFirst}</span>`
                        : `<span class="text-white text-lg font-bold">${safeFirst}</span>`;
                    const bgClass = iconUrl
                        ? 'bg-white border border-gray-100'
                        : 'bg-gradient-to-br from-blue-400 to-indigo-500';

                    return `
                    <div class="flex flex-col items-center gap-2 cursor-default group" title="${safeName}">
                        <div class="w-12 h-12 rounded-[14px] ${bgClass} flex items-center justify-center shadow-sm group-hover:shadow-md transition-all duration-300 group-hover:-translate-y-1 overflow-hidden">
                            ${iconHtml}
                        </div>
                        <span class="text-[11px] font-medium text-gray-500 group-hover:text-gray-800 transition-colors w-14 text-center truncate">${safeName}</span>
                    </div>`;
                }).join('');

                appsContainer.querySelectorAll('img[data-app-icon]').forEach(function(img) {
                    img.addEventListener('error', function() {
                        img.classList.add('hidden');
                        const fallback = img.nextElementSibling;
                        if (fallback) fallback.classList.remove('hidden');
                        if (img.parentElement) {
                            img.parentElement.classList.remove('bg-white', 'border', 'border-gray-100');
                            img.parentElement.classList.add('bg-gradient-to-br', 'from-blue-400', 'to-indigo-500');
                        }
                    }, { once: true });
                });
            } else {
                setText('app-count', '0');
                const emptyAppsMsg = !oafInstalled
                    ? '未安装 OpenAppFilter (OAF)，且未检测到可匹配的 DNS 域名特征（应用识别不可用）'
                    : '暂无活跃应用数据';
                appsContainer.innerHTML = `<div class="w-full text-center text-gray-400 text-xs mt-4">${escapeHtml(emptyAppsMsg)}</div>`;
            }
        }

        const CLASS_TRANSLATIONS = {
            'video': '视频娱乐', 'social': '社交沟通', 'developer': '开发编程', 'game': '游戏娱乐',
            'cloud': '云端服务', 'search': '搜索引擎', 'shopping': '网络购物', 'music': '音乐欣赏',
            'download': '文件下载', 'others': '其他应用', 'other': '其他应用',
            '视频': '视频娱乐', '社交': '社交沟通', '游戏': '游戏娱乐', '云服务': '云端服务',
            '搜索': '搜索引擎', '购物': '网络购物', '音乐': '音乐欣赏', '下载': '文件下载',
        };
        const distEmpty = document.getElementById('app-dist-empty');
        const distChartBox = document.getElementById('app-dist-chart');

        if (classStats.length > 0) {
            latestDonutData = classStats.map(function(s) {
                const raw = String((s && s.name) || '');
                const label = raw ? (CLASS_TRANSLATIONS[raw.toLowerCase()] || raw) : '其他应用';
                return { name: label, value: Math.max(0, Number(s && s.time) || 0) };
            });
            if (distEmpty) distEmpty.classList.add('hidden');
            if (distChartBox) distChartBox.classList.remove('hidden');
            if (!isCardHidden('app-dist')) {
                requestDonutChartRender();
            }
        } else {
            latestDonutData = [];
            if (distChartBox) distChartBox.classList.add('hidden');
            if (distEmpty) {
                distEmpty.textContent = !oafInstalled
                    ? '未安装 OpenAppFilter (OAF)，暂无应用分类统计数据'
                    : '暂无应用分类统计数据';
                distEmpty.classList.remove('hidden');
            }
        }
    }

    let configInitializedFromBackend = false;

    function renderAllFromDatabus(databus) {
        latestDatabus = databus;
        const degradedBanner = document.getElementById('oaf-degraded-banner');
        if (degradedBanner) {
            if (databus && databus.degraded) {
                degradedBanner.textContent = 'dashboard-core 未运行，已降级为 Lua 数据（部分指标不可用）';
                degradedBanner.classList.remove('hidden');
            } else if (!databus || !databus.oaf_status || !databus.oaf_status.message) {
                degradedBanner.classList.add('hidden');
            }
        }

        if (databus && databus.config && typeof normalizeDashboardConfig === 'function' && !configSavePending) {
            const normalized = normalizeDashboardConfig(databus.config);
            const changed = !configInitializedFromBackend
                || JSON.stringify(normalized.hidden_cards) !== JSON.stringify(currentConfig.hidden_cards)
                || JSON.stringify(normalized.aliases) !== JSON.stringify(currentConfig.aliases);
            currentConfig = normalized;
            if (changed) {
                configInitializedFromBackend = true;
                applyCardLayout();
            }
        }

        renderNetworkSection(databus);
        renderSystemSection(databus);
        renderTrafficSection(databus);
        renderDevicesSection(databus, false);
        renderOafAndDomainsAndApps(databus);
    }

    /* ------------------------------------------------------------------
     * 单 /databus 聚合轮询：document.hidden 暂停 + pollInFlight 防重叠 + setTimeout 链
     * ------------------------------------------------------------------ */
    const POLL_INTERVAL_MS = 3000;
    let pollTimerId = null;
    let pollInFlight = false;

    function clearPollTimer() {
        if (pollTimerId !== null) {
            clearTimeout(pollTimerId);
            pollTimerId = null;
        }
    }

    function scheduleNextPoll(delayMs) {
        clearPollTimer();
        if (document.hidden) return;
        pollTimerId = setTimeout(function() {
            pollTimerId = null;
            runPollCycle();
        }, delayMs);
    }

    async function runPollCycle() {
        if (document.hidden || pollInFlight) return;
        pollInFlight = true;
        try {
            const databus = await fetchDatabus();
            if (databus) {
                renderAllFromDatabus(databus);
            }
        } catch (err) {
            console.error('[Dashboard] /databus request failed:', err && err.message ? err.message : err);
            if (!latestDatabus) {
                setText('internet-status-text', '数据不可用');
                setText('internet-status-desc', '无法连接仪表盘后端 API' + (/^HTTP \d+$/.test(String((err && err.message) || '')) ? ': ' + err.message : ''));
            }
        } finally {
            pollInFlight = false;
            if (!document.hidden) {
                scheduleNextPoll(POLL_INTERVAL_MS);
            }
        }
    }

    document.addEventListener('visibilitychange', function() {
        if (document.hidden) {
            clearPollTimer();
        } else {
            clearPollTimer();
            runPollCycle();
        }
    });

    initNavButtons();
    initToolbarAndConfigEvents();
    applyCardLayout();
    runPollCycle();
})();
