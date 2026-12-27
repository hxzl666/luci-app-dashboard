/**
 * 本地离线调试专用 Mock 数据夹具（仅位于 test/ 目录）。
 * 说明：OpenWrt luci.mk 打包生产 ipk/apk 时仅收录 htdocs/、luasrc/、root/、po/，
 * test/ 目录不会进入任何生产安装包，确保生产环境零假数据代码。
 */
'use strict';

function createLocalDebugDatabusSnapshot(tick) {
    const step = Math.max(0, Number(tick) || 0);
    const nowSec = Math.floor(Date.now() / 1000);
    return {
        code: 0,
        timestamp: nowSec,
        status: {
            online: true,
            internet: 'up',
            online_reason: 'default-route',
            link_up: true,
            route_ready: true,
            probe_ok: true,
            conn_count: 128,
        },
        network_status: {
            internet: 0,
            online_reason: 'default-route',
            interface: 'eth0',
            network_uptime_raw: 86400 + step * 3,
            lan: { ip: '192.168.1.1', dns: ['192.168.1.1'] },
            wan: { ip: '100.64.0.2', ipv6: '', gateway: '100.64.0.1', dns: ['223.5.5.5'] },
        },
        system_status: {
            hostname: 'OpenWrt-Dev',
            model: 'Local Debug Fixture',
            firmware: 'OpenWrt 24.10',
            kernel: '6.6.0',
            has_temp: true,
            temp: 46.5,
            systime_raw: nowSec,
            uptime_raw: 86400 + step * 3,
            cpuUsage: 12,
            memUsage: 34,
        },
        interface_traffic: {
            interface: 'eth0',
            tx_bytes: 50 * 1024 * 1024 + step * 120000,
            rx_bytes: 300 * 1024 * 1024 + step * 640000,
            tx_rate: 40000,
            rx_rate: 213333,
            sampled_at: nowSec,
            source: 'local-debug-fixture',
        },
        devices: {
            total: 2,
            active: 2,
            list: [
                { mac: 'F0:18:98:11:22:33', ip: '192.168.1.101', hostname: 'Debug-Phone', name: 'Debug-Phone', alias: '', active: true, wifi: { signal: -51, ifname: 'phy0-ap0' }, sources: ['dhcp', 'arp', 'wifi'] },
                { mac: '11:22:33:44:55:66', ip: '192.168.1.105', hostname: 'Debug-Laptop', name: 'Debug-Laptop', alias: '', active: true, wifi: null, sources: ['dhcp', 'arp'] },
            ],
        },
        device_traffic: {
            available: false,
            source: 'none',
            reason: 'unavailable',
            counters: [],
        },
        oaf_status: {
            installed: false,
            running: false,
            degraded: true,
            mode: 'dns-heuristic',
            message: '本地调试夹具（未启用 OAF）',
        },
        online_apps: { total: 0, list: [], degraded: true },
        app_recognition: { available: false, degraded: true, source: 'none', engine: '', class_stats: [] },
        domains: { source: 'none', realtime_source: 'none', degraded: true, top: [], realtime: [] },
        realtime_urls: { source: 'none', degraded: true, total: 0, list: [] },
        config: { hidden_cards: [], aliases: {} },
    };
}

module.exports = {
    createLocalDebugDatabusSnapshot: createLocalDebugDatabusSnapshot,
};
