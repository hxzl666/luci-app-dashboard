-- Dashboard Controller
-- entry({"admin","dashboard"}) -> dashboard_dispatch()
--   -> renders main.htm OR serves authenticated, CSRF-protected JSON APIs

local nixio = require "nixio"
local fs = require "nixio.fs"
local bit = nixio.bit
if type(bit) ~= "table" or type(bit.bxor) ~= "function" then
    local ok_bit, bit_mod = pcall(require, "bit")
    if ok_bit and type(bit_mod) == "table" and type(bit_mod.bxor) == "function" then
        bit = bit_mod
    else
        -- Pure-Lua fallback (only bor/bxor/band on small ints are used)
        bit = {
            bxor = function(a, b)
                local r, m = 0, 1
                while a > 0 or b > 0 do
                    if (a % 2) ~= (b % 2) then r = r + m end
                    a = math.floor(a / 2); b = math.floor(b / 2); m = m * 2
                end
                return r
            end,
            bor = function(a, b)
                local r, m = 0, 1
                while a > 0 or b > 0 do
                    if (a % 2) == 1 or (b % 2) == 1 then r = r + m end
                    a = math.floor(a / 2); b = math.floor(b / 2); m = m * 2
                end
                return r
            end,
            band = function(a, b)
                local r, m = 0, 1
                while a > 0 and b > 0 do
                    if (a % 2) == 1 and (b % 2) == 1 then r = r + m end
                    a = math.floor(a / 2); b = math.floor(b / 2); m = m * 2
                end
                return r
            end,
        }
    end
end
local http = require "luci.http"
local util = require "luci.util"
local ok_jsonc, jsonc = pcall(require, "luci.jsonc")
if not ok_jsonc or type(jsonc) ~= "table" then
    local ok_cjson, cjson = pcall(require, "cjson")
    if ok_cjson and type(cjson) == "table" then
        jsonc = { parse = cjson.decode, stringify = cjson.encode }
    else
        error("luci.jsonc unavailable")
    end
end
-- Optional modules: a missing luci.model.uci / luci.i18n on newer LuCI must
-- not kill the whole controller (page renders via menu.d, API would 500).
local ok_uci, uci_mod = pcall(require, "luci.model.uci")
if not ok_uci or type(uci_mod) ~= "table" then
    uci_mod = { cursor = function() return nil end }
end
local ok_i18n, i18n = pcall(require, "luci.i18n")
local _ = (ok_i18n and type(i18n) == "table" and i18n.translate) or function(x) return x end

local M = {}

local DASHBOARD_VERSION = "0.3.2"
local DASHBOARD_CORE_HOST = "127.0.0.1"
local DASHBOARD_CORE_PORT = 19090
local DATABUS_CACHE_FILE = "/tmp/luci-dashboard-databus.json"
local DATABUS_LOCK_FILE = "/tmp/luci-dashboard-databus.lock"
local DATABUS_CACHE_TTL = 1
local DATABUS_STALE_MAX = 10

local ok_timeout_bin, HAS_TIMEOUT_BIN = pcall(fs.access, "/usr/bin/timeout")
HAS_TIMEOUT_BIN = (ok_timeout_bin and HAS_TIMEOUT_BIN) and true or false

-- 固定外部命令白名单：严禁拼接任何用户输入或动态参数
local FIXED_COMMANDS = {
    nlbw_mac = "/usr/sbin/nlbw -c json -g mac -n",
    nft_acct = "/usr/sbin/nft -j list counters table inet dashboard_acct",
    databus_uclient = "/bin/uclient-fetch -q -T 2 -O - http://127.0.0.1:19090/databus",
}

local ALLOWED_CARD_IDS = {
    ["summary"] = true,
    ["network"] = true,
    ["traffic"] = true,
    ["app-dist"] = true,
    ["active-apps"] = true,
    ["top-domains"] = true,
    ["system"] = true,
    ["devices"] = true,
    ["realtime-domains"] = true,
}

local CARD_ID_ORDER = {
    "summary", "network", "traffic", "app-dist", "active-apps",
    "top-domains", "system", "devices", "realtime-domains",
}

function M.index()
    local d = require "luci.dispatcher"
    local page = d.entry({ "admin", "dashboard" }, d.call("dashboard_dispatch"), _("Dashboard"), 1)
    page.leaf = true
    local api = d.entry({ "admin", "dashboard", "api" }, d.call("dashboard_dispatch"))
    api.leaf = true
end

local function trim(value)
    local s = tostring(value or "")
    s = s:gsub("^%s+", "")
    s = s:gsub("%s+$", "")
    return s
end

local function constant_time_eq(a, b)
    if type(a) ~= "string" or type(b) ~= "string" then
        return false
    end
    if #a == 0 or #a ~= #b then
        return false
    end
    local diff = 0
    for i = 1, #a do
        diff = bit.bor(diff, bit.bxor(a:byte(i), b:byte(i)))
    end
    return diff == 0
end

local function normalize_mac(value)
    local raw = trim(value):upper():gsub("%-", ":")
    if not raw:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then
        return nil
    end
    if raw == "00:00:00:00:00:00" or raw == "FF:FF:FF:FF:FF:FF" then
        return nil
    end
    return raw
end

local function mac12_to_colon(hex12)
    local clean = trim(hex12):upper()
    if not clean:match("^%x%x%x%x%x%x%x%x%x%x%x%x$") then
        return nil
    end
    local formatted = clean:gsub("(%x%x)(%x%x)(%x%x)(%x%x)(%x%x)(%x%x)", "%1:%2:%3:%4:%5:%6")
    return normalize_mac(formatted)
end

local function clean_label(value, max_len)
    local limit = max_len or 64
    local s = trim(value):gsub("[%z\1-\31\127]", "")
    if s == "" or s == "*" then
        return ""
    end
    if #s > limit then
        s = s:sub(1, limit)
    end
    return s
end

local function try_acquire_lock(lock_path)
    -- nixio.open flags must be open_flags() numbers; a raw "wronly" string is
    -- parsed as fopen-style flags and may throw on some builds. Never let a
    -- lock failure take down the whole databus: degrade to no-lock instead.
    local ok, fd = pcall(function() return nixio.open(lock_path, nixio.open_flags("creat", "wronly"), 384) end)
    if not ok or not fd then
        return nil
    end
    local ok_lock, locked = pcall(function() return fd:lock("tlock") end)
    if ok_lock and locked then
        return fd
    end
    pcall(function() fd:close() end)
    return nil
end

local function release_lock(fd)
    if fd then
        pcall(function() fd:lock("ulock") end)
        pcall(function() fd:close() end)
    end
end

local function read_cache_file(cache_path, max_age)
    local ok_stat, st = pcall(fs.stat, cache_path)
    if not ok_stat then return nil end
    if not st or not st.mtime then
        return nil
    end
    local age = os.time() - (tonumber(st.mtime) or 0)
    if age < 0 or age > max_age then
        return nil
    end
    local ok_read, raw = pcall(fs.readfile, cache_path)
    if not ok_read then return nil end
    if not raw or raw == "" then
        return nil
    end
    return raw
end

local function write_cache_file(cache_path, content)
    if not content or content == "" then
        return
    end
    local tmp = cache_path .. ".tmp." .. tostring(nixio.getpid())
    local ok_write, wrote = pcall(fs.writefile, tmp, content)
    if ok_write and wrote then
        pcall(fs.rename, tmp, cache_path)
    else
        pcall(fs.unlink, tmp)
    end
end

-- 严格受控的只读固定命令执行器：带超时 + TTL 缓存 + 单飞文件锁防进程风暴
local function run_fixed_command(key, ttl_sec, timeout_sec)
    local base_cmd = FIXED_COMMANDS[key]
    if not base_cmd then
        return ""
    end

    local ttl = tonumber(ttl_sec) or 2
    local cache_path = "/tmp/luci-dashboard-cmd-" .. key .. ".cache"
    local lock_path = "/tmp/luci-dashboard-cmd-" .. key .. ".lock"

    if ttl > 0 then
        local cached = read_cache_file(cache_path, ttl)
        if cached then
            return cached
        end
    end

    local lock_fd = try_acquire_lock(lock_path)
    if not lock_fd then
        return read_cache_file(cache_path, DATABUS_STALE_MAX) or ""
    end

    local full_cmd
    local tsec = math.max(1, math.floor(tonumber(timeout_sec) or 2))
    if HAS_TIMEOUT_BIN then
        full_cmd = "/usr/bin/timeout " .. tostring(tsec) .. " " .. base_cmd .. " 2>/dev/null"
    else
        full_cmd = base_cmd .. " 2>/dev/null"
    end

    local out = ""
    local ok_pipe, pipe = pcall(io.popen, full_cmd, "r")
    if ok_pipe and pipe then
        local ok_read, data = pcall(function() return pipe:read(524288) end)
        out = (ok_read and data) or ""
        pcall(function() pipe:close() end)
    end
    out = out:gsub("%s+$", "")

    if ttl > 0 and out ~= "" then
        write_cache_file(cache_path, out)
    end

    release_lock(lock_fd)
    return out
end

local function check_session()
    -- Prefer the already-authenticated ucode LuCI dispatcher context.
    local ok_disp, disp = pcall(require, "luci.dispatcher")
    if ok_disp and type(disp) == "table" and type(disp.context) == "table" then
        local ctx = disp.context
        if type(ctx.authtoken) == "string" and #ctx.authtoken >= 16 then
            return trim(ctx.authsession or "context"), {
                token = ctx.authtoken,
                username = trim(ctx.authuser or ""),
            }
        end
    end
    local https = trim(http.getenv("HTTPS") or ""):lower()
    local keys = (https == "on" or https == "1")
        and { "sysauth_https", "sysauth_http", "sysauth" }
        or { "sysauth_http", "sysauth_https", "sysauth" }
    for _, key in ipairs(keys) do
        local sid = trim(http.getcookie(key) or "")
        if sid ~= "" and sid:match("^[%w_%-]+$") then
            local ok, resp = pcall(util.ubus, "session", "get", { ubus_rpc_session = sid })
            local sdat = ok and resp or nil
            if type(sdat) == "table" and
                type(sdat.values) == "table" and
                type(sdat.values.token) == "string" and
                #sdat.values.token >= 16 then
                return sid, sdat.values
            end
        end
    end
    return nil, nil
end

local function extract_url_host(url)
    local raw = trim(url):lower()
    if raw == "" then
        return nil
    end
    local hostport = raw:match("^https?://([^/%?#]+)")
    if hostport then
        hostport = hostport:gsub(":80$", ""):gsub(":443$", "")
    end
    return hostport
end

local function verify_csrf_and_origin(session_values, require_token)
    local expected_token = type(session_values) == "table" and trim(session_values.token or "") or ""
    if expected_token == "" then
        return false, "missing session token"
    end

    local sec_fetch_site = trim(http.getenv("HTTP_SEC_FETCH_SITE") or ""):lower()
    if sec_fetch_site == "cross-site" then
        return false, "cross-site request forbidden"
    end

    local origin = trim(http.getenv("HTTP_ORIGIN") or "")
    if origin == "null" then
        return false, "null origin forbidden"
    end

    local hdr_token = trim(http.getenv("HTTP_X_CSRF_TOKEN") or "")
    local header_token_ok = constant_time_eq(hdr_token, expected_token)

    local qs_raw = trim(http.getenv("QUERY_STRING") or ""):match("token=([^&]+)")
    local qs_token = qs_raw and util.urldecode(qs_raw) or ""
    local token_ok = header_token_ok or constant_time_eq(qs_token, expected_token)

    -- 自定义请求头 X-CSRF-Token 命中会话密钥且非 cross-site：
    -- 跨站脚本无法伪造自定义请求头（无 CORS 放行）且无法获知会话 token，同时兼容未透传 Host 的反向代理
    if header_token_ok then
        return true, nil
    end

    local host = trim(http.getenv("HTTP_HOST") or ""):lower():gsub(":80$", ""):gsub(":443$", "")
    local referer = trim(http.getenv("HTTP_REFERER") or "")
    local same_origin_proven = (sec_fetch_site == "same-origin")

    if origin ~= "" then
        local origin_host = extract_url_host(origin)
        if not origin_host or host == "" or origin_host ~= host then
            return false, "origin host mismatch"
        end
        same_origin_proven = true
    end

    if referer ~= "" then
        local referer_host = extract_url_host(referer)
        if not referer_host or host == "" or referer_host ~= host then
            return false, "referer host mismatch"
        end
        same_origin_proven = true
    end

    if require_token then
        if not token_ok then
            return false, "invalid CSRF token"
        end
        return true, nil
    end

    -- 只读 GET：会话已鉴权且非 cross-site/异源 Origin 时放行；
    -- 局域网 HTTP 常无 Sec-Fetch-Site/Origin，不能因此误杀。写接口仍强制 token。
    if token_ok or same_origin_proven or (origin == "" and referer == "" and sec_fetch_site == "") then
        return true, nil
    end

    return false, "CSRF or same-origin evidence required"
end

local function write_json(payload, status_code, status_text)
    if status_code and type(http.status) == "function" then
        http.status(status_code, status_text or "")
    end
    http.header("Cache-Control", "no-store")
    http.header("X-Content-Type-Options", "nosniff")
    http.prepare_content("application/json")
    local ok_enc, encoded = pcall(jsonc.stringify, payload or {})
    if not ok_enc or type(encoded) ~= "string" then
        encoded = '{"code":' .. tostring(status_code or 500) .. ',"degraded":true,"error":"json encode failed"}'
    end
    http.write(encoded)
end

local function dashboard_core_error()
    return {
        code = 503,
        error = "dashboard-core unavailable",
    }
end

-- 优先使用 nixio TCP socket 直连本机 127.0.0.1:19090（零子进程开销，带 2s 超时）
local function fetch_databus_via_socket()
    if not nixio or type(nixio.socket) ~= "function" then
        return nil
    end
    local ok_sock, sock = pcall(nixio.socket, "inet", "stream")
    if not ok_sock or not sock then
        return nil
    end

    pcall(function()
        sock:setopt("socket", "rcvtimeo", 2)
        sock:setopt("socket", "sndtimeo", 2)
    end)

    local ok_call, ok_conn = pcall(function() return sock:connect(DASHBOARD_CORE_HOST, DASHBOARD_CORE_PORT) end)
    if not ok_call or not ok_conn then
        pcall(function() sock:close() end)
        return nil
    end

    local req = "GET /databus HTTP/1.0\r\nHost: 127.0.0.1:19090\r\nAccept: application/json\r\nConnection: close\r\n\r\n"
    local ok_send, sent = pcall(function() return sock:send(req) end)
    if not ok_send or not sent then
        pcall(function() sock:close() end)
        return nil
    end

    local chunks = {}
    local total = 0
    while total < 1048576 do
        local ok_recv, chunk = pcall(function() return sock:recv(16384) end)
        if not ok_recv then break end
        if not chunk or #chunk == 0 then
            break
        end
        chunks[#chunks + 1] = chunk
        total = total + #chunk
    end
    pcall(function() sock:close() end)

    local resp = table.concat(chunks)
    local status_code = tonumber(resp:match("^HTTP/%d+%.%d+%s+(%d+)"))
    if status_code ~= 200 then
        return nil
    end
    local body = resp:match("\r\n\r\n(.*)$") or resp:match("\n\n(.*)$")
    return body
end

local function fetch_dashboard_core_databus()
    local cached_raw = read_cache_file(DATABUS_CACHE_FILE, DATABUS_CACHE_TTL)
    if cached_raw then
        local ok_dec, decoded = pcall(jsonc.parse, cached_raw)
        if not ok_dec then decoded = nil end
        if type(decoded) == "table" then
            return decoded
        end
    end

    local lock_fd = try_acquire_lock(DATABUS_LOCK_FILE)
    if not lock_fd then
        local stale_raw = read_cache_file(DATABUS_CACHE_FILE, DATABUS_STALE_MAX)
        if stale_raw then
            local ok_dec2, decoded = pcall(jsonc.parse, stale_raw)
            if not ok_dec2 then decoded = nil end
            if type(decoded) == "table" then
                return decoded
            end
        end
    end

    local raw = fetch_databus_via_socket()
    if not raw or raw == "" then
        local ok_acc, has_uclient = pcall(fs.access, "/bin/uclient-fetch")
        if ok_acc and has_uclient then
            raw = run_fixed_command("databus_uclient", 0, 2)
        end
    end

    local decoded = nil
    if raw and raw ~= "" then
        local ok_dec3, parsed = pcall(jsonc.parse, raw)
        if ok_dec3 then decoded = parsed end
    end
    if type(decoded) == "table" then
        if decoded.code == nil then
            decoded.code = 0
        end
        if decoded.timestamp == nil then
            decoded.timestamp = os.time()
        end
        write_cache_file(DATABUS_CACHE_FILE, raw)
        release_lock(lock_fd)
        return decoded
    end

    release_lock(lock_fd)
    return nil
end

-- 读取热传感器 /sys/class/thermal 与 /sys/class/hwmon（无传感器时明确 has_temp=false）
local function probe_temperature()
    local candidates = {}
    if type(fs.glob) == "function" then
        local function collect_glob(pattern)
            local ok_glob, iter = pcall(fs.glob, pattern)
            if not ok_glob or type(iter) ~= "function" then return end
            while true do
                local ok_next, path = pcall(iter)
                if not ok_next or not path then break end
                candidates[#candidates + 1] = path
            end
        end
        collect_glob("/sys/class/thermal/thermal_zone*/temp")
        collect_glob("/sys/class/hwmon/hwmon*/temp*_input")
    else
        for i = 0, 9 do
            candidates[#candidates + 1] = "/sys/class/thermal/thermal_zone" .. i .. "/temp"
        end
        for i = 0, 9 do
            for j = 1, 4 do
                candidates[#candidates + 1] = "/sys/class/hwmon/hwmon" .. i .. "/temp" .. j .. "_input"
            end
        end
    end

    for _, path in ipairs(candidates) do
        local fp = io.open(path, "r")
        if fp then
            local line = fp:read("*l")
            fp:close()
            local val = tonumber(trim(line or ""))
            if val and val > 0 then
                if val >= 1000 then
                    val = math.floor((val / 1000) * 10 + 0.5) / 10
                end
                if val > 0 and val < 150 then
                    return val, true
                end
            end
        end
    end

    return nil, false
end

local function ensure_temperature_info(sys_status)
    if type(sys_status) ~= "table" then
        return
    end
    if sys_status.has_temp == true and tonumber(sys_status.temp) and tonumber(sys_status.temp) > 0 then
        return
    end
    local current_temp = tonumber(sys_status.temp)
    if sys_status.has_temp == nil and current_temp and current_temp > 0 and current_temp < 150 then
        sys_status.has_temp = true
        return
    end
    local temp_val, found = probe_temperature()
    if found then
        sys_status.temp = temp_val
        sys_status.has_temp = true
    else
        sys_status.temp = nil
        sys_status.has_temp = false
    end
end

-- UCI /etc/config/dashboard 读写（仅操作 dashboard UCI 配置）
local function ensure_uci_dashboard_file()
    if not fs.access("/etc/config/dashboard") then
        if fs.mkdirr then
            fs.mkdirr("/etc/config")
        end
        fs.writefile("/etc/config/dashboard", "config main 'main'\n\toption enabled '1'\n")
    end
end

local function read_dashboard_config()
    local hidden_cards = {}
    local hidden_seen = {}
    local aliases = {}

    if not fs.access("/etc/config/dashboard") then
        return {
            hidden_cards = hidden_cards,
            aliases = aliases,
        }
    end

    local ok_cursor, cur = pcall(uci_mod.cursor)
    if not ok_cursor or not cur then
        return {
            hidden_cards = hidden_cards,
            aliases = aliases,
        }
    end

    local ok_get, raw_hidden = pcall(function() return cur:get("dashboard", "main", "hidden_card") end)
    if not ok_get then raw_hidden = nil end
    if type(raw_hidden) == "string" then
        raw_hidden = { raw_hidden }
    end
    if type(raw_hidden) == "table" then
        for _, id in ipairs(raw_hidden) do
            local cid = trim(id)
            if ALLOWED_CARD_IDS[cid] and not hidden_seen[cid] then
                hidden_seen[cid] = true
                hidden_cards[#hidden_cards + 1] = cid
            end
        end
    end

    pcall(function()
        cur:foreach("dashboard", "device", function(sec)
            local mac = normalize_mac(sec.mac)
            local alias = clean_label(sec.alias, 64)
            if mac and alias ~= "" then
                aliases[mac] = alias
            end
        end)
    end)

    return {
        hidden_cards = hidden_cards,
        aliases = aliases,
    }
end

local function set_uci_hidden_cards(cur, list)
    local valid = {}
    local seen = {}
    if type(list) == "table" then
        for _, id in ipairs(list) do
            local cid = trim(id)
            if ALLOWED_CARD_IDS[cid] and not seen[cid] then
                seen[cid] = true
                valid[#valid + 1] = cid
            end
        end
    end

    if not cur:get("dashboard", "main") then
        cur:set("dashboard", "main", "main")
        cur:set("dashboard", "main", "enabled", "1")
    end

    cur:delete("dashboard", "main", "hidden_card")
    if #valid > 0 then
        cur:set_list("dashboard", "main", "hidden_card", valid)
    end
end

local function mac_to_uci_section(mac)
    return "dev_" .. mac:gsub(":", ""):lower()
end

local function set_uci_alias(cur, raw_mac, raw_alias)
    local mac = normalize_mac(raw_mac)
    if not mac then
        return false, "invalid MAC address"
    end
    local sec_name = mac_to_uci_section(mac)
    local alias = clean_label(raw_alias, 64)
    if alias == "" then
        cur:delete("dashboard", sec_name)
    else
        cur:set("dashboard", sec_name, "device")
        cur:set("dashboard", sec_name, "mac", mac)
        cur:set("dashboard", sec_name, "alias", alias)
    end
    return true, nil
end

local function update_dashboard_config(payload)
    if type(payload) ~= "table" then
        return nil, "invalid JSON payload"
    end

    ensure_uci_dashboard_file()
    local ok_cursor, cur = pcall(uci_mod.cursor)
    if not ok_cursor or not cur then
        return nil, "UCI cursor unavailable"
    end

    if not cur:get("dashboard", "main") then
        cur:set("dashboard", "main", "main")
        cur:set("dashboard", "main", "enabled", "1")
    end

    local action = trim(payload.action or "")
    if action == "reset_layout" then
        cur:delete("dashboard", "main", "hidden_card")
    elseif action == "reset" then
        cur:delete("dashboard", "main", "hidden_card")
        local to_delete = {}
        cur:foreach("dashboard", "device", function(sec)
            if sec[".name"] then
                to_delete[#to_delete + 1] = sec[".name"]
            end
        end)
        for _, sec_name in ipairs(to_delete) do
            cur:delete("dashboard", sec_name)
        end
    elseif action == "set_cards" then
        set_uci_hidden_cards(cur, payload.hidden_cards)
    elseif action == "set_alias" then
        local ok_alias, alias_err = set_uci_alias(cur, payload.mac, payload.alias)
        if not ok_alias then
            return nil, alias_err
        end
    else
        if payload.hidden_cards ~= nil then
            set_uci_hidden_cards(cur, payload.hidden_cards)
        end
        if type(payload.aliases) == "table" then
            local existing = {}
            cur:foreach("dashboard", "device", function(sec)
                if sec[".name"] then
                    existing[#existing + 1] = sec[".name"]
                end
            end)
            for _, sec_name in ipairs(existing) do
                cur:delete("dashboard", sec_name)
            end
            for raw_mac, raw_alias in pairs(payload.aliases) do
                set_uci_alias(cur, raw_mac, raw_alias)
            end
        end
    end

    local ok_commit = cur:commit("dashboard")
    if not ok_commit then
        return nil, "failed to commit dashboard UCI"
    end

    return read_dashboard_config(), nil
end

-- 设备三源采集：DHCP 租约 (luci-rpc getDHCPLeases + /tmp/dhcp.leases) + ARP + WiFi assoclist (iwinfo)
local function collect_dhcp_leases()
    local leases = {}
    local ok_rpc, rpc_res = pcall(util.ubus, "luci-rpc", "getDHCPLeases", {})
    if ok_rpc and type(rpc_res) == "table" and type(rpc_res.dhcp_leases) == "table" then
        for _, item in ipairs(rpc_res.dhcp_leases) do
            local mac = normalize_mac(item.macaddr or item.mac)
            if mac then
                leases[#leases + 1] = {
                    mac = mac,
                    ip = trim(item.ipaddr or item.ip or ""),
                    hostname = clean_label(item.hostname or "", 64),
                }
            end
        end
    end

    local fp = io.open("/tmp/dhcp.leases", "r")
    if fp then
        for line in fp:lines() do
            local _, raw_mac, ip, host = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S*)")
            local mac = normalize_mac(raw_mac)
            if mac then
                leases[#leases + 1] = {
                    mac = mac,
                    ip = trim(ip or ""),
                    hostname = clean_label(host or "", 64),
                }
            end
        end
        fp:close()
    end

    return leases
end

local function collect_arp_entries()
    local entries = {}
    local fp = io.open("/proc/net/arp", "r")
    if not fp then
        return entries
    end
    local first = true
    for line in fp:lines() do
        if first then
            first = false
        else
            local ip, _, flags, raw_mac, _, dev = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
            local mac = normalize_mac(raw_mac)
            if mac and ip then
                entries[#entries + 1] = {
                    mac = mac,
                    ip = trim(ip),
                    flags = trim(flags or "0x0"),
                    device = trim(dev or ""),
                }
            end
        end
    end
    fp:close()
    return entries
end

local function collect_wifi_assoclist()
    local stations = {}
    local wifi_devs = {}
    local dev_seen = {}

    local ok_iw, iw_res = pcall(util.ubus, "iwinfo", "devices", {})
    if ok_iw and type(iw_res) == "table" and type(iw_res.devices) == "table" then
        for _, ifname in ipairs(iw_res.devices) do
            local name = trim(ifname)
            if name ~= "" and not dev_seen[name] then
                dev_seen[name] = true
                wifi_devs[#wifi_devs + 1] = name
            end
        end
    end

    if #wifi_devs == 0 then
        local ok_wl, wl_res = pcall(util.ubus, "network.wireless", "status", {})
        if ok_wl and type(wl_res) == "table" then
            for _, radio in pairs(wl_res) do
                if type(radio) == "table" and type(radio.interfaces) == "table" then
                    for _, iface in ipairs(radio.interfaces) do
                        local name = type(iface) == "table" and trim(iface.ifname or "") or ""
                        if name ~= "" and not dev_seen[name] then
                            dev_seen[name] = true
                            wifi_devs[#wifi_devs + 1] = name
                        end
                    end
                end
            end
        end
    end

    for _, ifname in ipairs(wifi_devs) do
        local ok_assoc, assoc_res = pcall(util.ubus, "iwinfo", "assoclist", { device = ifname })
        if ok_assoc and type(assoc_res) == "table" and type(assoc_res.results) == "table" then
            for _, sta in ipairs(assoc_res.results) do
                local mac = normalize_mac(sta.mac)
                if mac then
                    stations[#stations + 1] = {
                        mac = mac,
                        signal = tonumber(sta.signal),
                        noise = tonumber(sta.noise),
                        ifname = ifname,
                    }
                end
            end
        end
    end

    return stations
end

local function is_complete_arp_flag(flags)
    local num = tonumber(tostring(flags or "0x0"), 16) or 0
    return bit.band(num, 0x2) == 0x2
end

local function merge_three_source_devices(sources, aliases)
    local by_mac = {}
    local order = {}
    local alias_map = type(aliases) == "table" and aliases or {}

    local function get_entry(mac)
        local dev = by_mac[mac]
        if not dev then
            dev = {
                mac = mac,
                ip = "",
                ips = {},
                hostname = "",
                alias = "",
                name = "",
                active = false,
                wifi = nil,
                sources = {},
                _src_seen = {},
                _ip_seen = {},
            }
            by_mac[mac] = dev
            order[#order + 1] = dev
        end
        return dev
    end

    local function add_source(dev, src_name)
        if not dev._src_seen[src_name] then
            dev._src_seen[src_name] = true
            dev.sources[#dev.sources + 1] = src_name
        end
    end

    local function add_ip(dev, ip, preferred)
        local val = trim(ip)
        if val == "" then
            return
        end
        if not dev._ip_seen[val] then
            dev._ip_seen[val] = true
            dev.ips[#dev.ips + 1] = val
        end
        if preferred or dev.ip == "" then
            dev.ip = val
        end
    end

    for _, lease in ipairs(sources.dhcp or {}) do
        local mac = normalize_mac(lease.mac)
        if mac then
            local dev = get_entry(mac)
            add_source(dev, "dhcp")
            add_ip(dev, lease.ip, false)
            if dev.hostname == "" and lease.hostname and lease.hostname ~= "" then
                dev.hostname = lease.hostname
            end
        end
    end

    for _, row in ipairs(sources.arp or {}) do
        local mac = normalize_mac(row.mac)
        if mac and is_complete_arp_flag(row.flags) then
            local dev = get_entry(mac)
            add_source(dev, "arp")
            add_ip(dev, row.ip, true)
            dev.active = true
        end
    end

    for _, sta in ipairs(sources.wifi or {}) do
        local mac = normalize_mac(sta.mac)
        if mac then
            local dev = get_entry(mac)
            add_source(dev, "wifi")
            dev.active = true
            local sig = tonumber(sta.signal)
            local prev_sig = dev.wifi and tonumber(dev.wifi.signal) or nil
            if not dev.wifi or (sig and (not prev_sig or sig > prev_sig)) then
                dev.wifi = {
                    signal = sig,
                    noise = tonumber(sta.noise),
                    ifname = sta.ifname or "",
                }
            end
        end
    end

    local active_count = 0
    for _, dev in ipairs(order) do
        dev._src_seen = nil
        dev._ip_seen = nil
        dev.alias = alias_map[dev.mac] or ""
        dev.name = dev.alias ~= "" and dev.alias or dev.hostname
        if dev.active then
            active_count = active_count + 1
        end
    end

    table.sort(order, function(a, b)
        if a.active ~= b.active then
            return a.active
        end
        local ka = (a.name ~= "" and a.name or (a.ip ~= "" and a.ip or a.mac)):lower()
        local kb = (b.name ~= "" and b.name or (b.ip ~= "" and b.ip or b.mac)):lower()
        return ka < kb
    end)

    return order, active_count
end

-- 单设备流量计数器采集：nlbwmon 优先，nftables inet dashboard_acct 命名计数器兜底
local function parse_nlbw_json(raw)
    if not raw or raw == "" then
        return nil
    end
    local ok_parse, parsed = pcall(jsonc.parse, raw)
    if not ok_parse then return nil end
    if type(parsed) ~= "table" or type(parsed.columns) ~= "table" or type(parsed.data) ~= "table" then
        return nil
    end

    local mac_idx, ip_idx, rx_idx, tx_idx
    for idx, col in ipairs(parsed.columns) do
        local name = tostring(col or ""):lower()
        if name == "mac" then
            mac_idx = idx
        elseif name == "ip" then
            ip_idx = idx
        elseif name == "rx_bytes" or name == "dl_bytes" then
            rx_idx = idx
        elseif name == "tx_bytes" or name == "ul_bytes" then
            tx_idx = idx
        end
    end

    if not rx_idx or not tx_idx or (not mac_idx and not ip_idx) then
        return nil
    end

    local by_key = {}
    local order = {}
    for _, row in ipairs(parsed.data) do
        if type(row) == "table" then
            local mac = mac_idx and normalize_mac(row[mac_idx]) or nil
            local ip = ip_idx and trim(row[ip_idx] or "") or ""
            local key = mac or (ip ~= "" and ip or nil)
            local rx = tonumber(row[rx_idx])
            local tx = tonumber(row[tx_idx])
            if key and rx and tx and rx >= 0 and tx >= 0 then
                local item = by_key[key]
                if not item then
                    item = { mac = mac or "", ip = ip, rx_bytes = 0, tx_bytes = 0 }
                    by_key[key] = item
                    order[#order + 1] = item
                end
                item.rx_bytes = item.rx_bytes + math.floor(rx)
                item.tx_bytes = item.tx_bytes + math.floor(tx)
            end
        end
    end

    return order
end

local function parse_nft_acct_json(raw)
    if not raw or raw == "" then
        return nil
    end
    local ok_parse, parsed = pcall(jsonc.parse, raw)
    if not ok_parse then return nil end
    if type(parsed) ~= "table" or type(parsed.nftables) ~= "table" then
        return nil
    end

    local by_mac = {}
    local order = {}
    local saw_table = false

    for _, entry in ipairs(parsed.nftables) do
        if type(entry) == "table" then
            if type(entry.metainfo) == "table" then
                saw_table = true
            end
            local c = entry.counter
            if type(c) == "table" and tostring(c.table or "") == "dashboard_acct" then
                saw_table = true
                local cname = tostring(c.name or "")
                local dir, hex12 = cname:match("^dashboard_(down|up)_([0-9a-fA-F]+)$")
                if not dir then
                    dir, hex12 = cname:match("^(down|up)_([0-9a-fA-F]+)$")
                end
                if not dir then
                    dir, hex12 = cname:match("^(rx|tx)_([0-9a-fA-F]+)$")
                end
                local mac = hex12 and mac12_to_colon(hex12) or nil
                local bytes = tonumber(c.bytes)
                local handle = tonumber(c.handle)
                if mac and bytes and bytes >= 0 then
                    local item = by_mac[mac]
                    if not item then
                        item = {
                            mac = mac,
                            rx_bytes = 0,
                            tx_bytes = 0,
                            _rx_h = "",
                            _tx_h = "",
                        }
                        by_mac[mac] = item
                        order[#order + 1] = item
                    end
                    if dir == "down" or dir == "rx" then
                        item.rx_bytes = math.floor(bytes)
                        item._rx_h = handle and tostring(handle) or ""
                    else
                        item.tx_bytes = math.floor(bytes)
                        item._tx_h = handle and tostring(handle) or ""
                    end
                end
            end
        end
    end

    if not saw_table then
        return nil
    end

    for _, item in ipairs(order) do
        if item._rx_h ~= "" or item._tx_h ~= "" then
            item.handle = item._rx_h .. ":" .. item._tx_h
        end
        item._rx_h = nil
        item._tx_h = nil
    end

    return order
end

local function collect_device_traffic_counters()
    if fs.access("/usr/sbin/nlbw") then
        local raw = run_fixed_command("nlbw_mac", 2, 2)
        local counters = parse_nlbw_json(raw)
        if counters then
            return {
                available = true,
                source = "nlbwmon",
                reason = "",
                counters = counters,
            }
        end
    end

    if fs.access("/usr/sbin/nft") then
        local raw = run_fixed_command("nft_acct", 2, 2)
        local counters = parse_nft_acct_json(raw)
        if counters then
            return {
                available = true,
                source = "nft-dashboard_acct",
                reason = "",
                counters = counters,
            }
        end
    end

    return {
        available = false,
        source = "none",
        reason = "unavailable",
        message = "未安装 nlbwmon 且未配置 nftables inet dashboard_acct 计数器，单设备速率不可用",
        counters = {},
    }
end

local function build_oaf_status_data()
    local ok, oaf = pcall(require, "luci.controller.api.oaf")
    if ok and oaf and type(oaf.get_status_data) == "function" then
        local ok_status, data = pcall(oaf.get_status_data)
        if ok_status and type(data) == "table" then
            return data
        end
    end

    return {
        success = false,
        oaf_installed = false,
        oaf_running = false,
        degraded = true,
        available = false,
        engine = "",
        current_version = "",
        active_apps = {},
        class_stats = {},
    }
end

-- dashboard-core 不可用时的 Lua 降级 databus：页面仍可用（设备/配置由 enrich 补齐），
-- 明确标记 degraded，不冒充 core 数据。
local function read_first_line(path)
    local fp = io.open(path, "r")
    if not fp then return "" end
    local line = fp:read("*l") or ""
    fp:close()
    return trim(line)
end

local function build_fallback_databus()
    local uptime = tonumber((read_first_line("/proc/uptime"):match("^(%S+)"))) or 0
    local mem_total, mem_avail = 0, 0
    local fp = io.open("/proc/meminfo", "r")
    if fp then
        for line in fp:lines() do
            local v = line:match("^MemTotal:%s*(%d+)")
            if v then mem_total = tonumber(v) or 0 end
            v = line:match("^MemAvailable:%s*(%d+)")
            if v then mem_avail = tonumber(v) or 0 end
        end
        fp:close()
    end
    local mem_usage = 0
    if mem_total > 0 then
        mem_usage = math.max(0, math.min(100, math.floor((mem_total - mem_avail) * 100 / mem_total + 0.5)))
    end

    local rx_bytes, tx_bytes, iface = 0, 0, ""
    fp = io.open("/proc/net/dev", "r")
    if fp then
        for line in fp:lines() do
            local name, rest = line:match("^%s*([^:]+):%s*(.+)$")
            if name and name ~= "lo" then
                local fields = {}
                for f in rest:gmatch("%S+") do fields[#fields + 1] = tonumber(f) or 0 end
                if #fields >= 9 and (fields[1] + fields[9]) > (rx_bytes + tx_bytes) then
                    iface, rx_bytes, tx_bytes = name, fields[1], fields[9]
                end
            end
        end
        fp:close()
    end

    local wan_ip, wan_gw, lan_ip, dns_list = "", "", "", {}
    local ok, dump = pcall(util.ubus, "network.interface", "dump", {})
    if ok and type(dump) == "table" and type(dump.interface) == "table" then
        for _, itf in ipairs(dump.interface) do
            local addr = ""
            if type(itf["ipv4-address"]) == "table" and type(itf["ipv4-address"][1]) == "table" then
                addr = trim(itf["ipv4-address"][1].address or "")
            end
            if itf.interface == "wan" and addr ~= "" then
                wan_ip = addr
                if type(itf.route) == "table" then
                    for _, r in ipairs(itf.route) do
                        if r.target == "0.0.0.0" and r.nexthop then wan_gw = trim(r.nexthop) end
                    end
                end
                if type(itf["dns-server"]) == "table" then dns_list = itf["dns-server"] end
            elseif itf.interface == "lan" and addr ~= "" then
                lan_ip = addr
            end
        end
    end

    local hostname, model, firmware = "", "", ""
    local ok2, board = pcall(util.ubus, "system", "board", {})
    if ok2 and type(board) == "table" then
        hostname = trim(board.hostname or "")
        model = trim(board.model or "")
        if type(board.release) == "table" then
            firmware = trim((board.release.distribution or "") .. " " .. (board.release.version or ""))
        end
    end
    if hostname == "" then hostname = read_first_line("/proc/sys/kernel/hostname") end

    return {
        code = 0,
        timestamp = os.time(),
        degraded = true,
        degraded_reason = "dashboard-core unavailable, Lua fallback databus",
        status = {
            online = wan_ip ~= "",
            internet = wan_ip ~= "" and "up" or "down",
            online_reason = "lua-fallback",
            link_up = wan_ip ~= "",
            route_ready = wan_gw ~= "",
            probe_ok = false,
            conn_count = tonumber(read_first_line("/proc/sys/net/netfilter/nf_conntrack_count")) or 0,
        },
        network_status = {
            internet = wan_ip ~= "" and 0 or 1,
            online_reason = "lua-fallback",
            interface = iface,
            network_uptime_raw = math.floor(uptime),
            lan = { ip = lan_ip, dns = dns_list },
            wan = { ip = wan_ip, gateway = wan_gw, dns = dns_list },
        },
        system_status = {
            hostname = hostname,
            model = model,
            firmware = firmware,
            kernel = read_first_line("/proc/sys/kernel/osrelease"),
            has_temp = false,
            systime_raw = os.time(),
            uptime_raw = math.floor(uptime),
            cpuUsage = 0,
            memUsage = mem_usage,
        },
        interface_traffic = {
            interface = iface,
            rx_bytes = rx_bytes,
            tx_bytes = tx_bytes,
            sampled_at = os.time(),
            source = "lua-fallback",
            history = { slots = 80, items = {} },
        },
        domains = { source = "none", realtime_source = "none", top = {}, recent = {}, realtime = {} },
        realtime_urls = { source = "none", total = 0, list = {} },
        online_apps = { total = 0, list = {}, source = "none" },
        devices = { total = 0, active = 0, list = {} },
    }
end

local function enrich_databus(data)
    if type(data) ~= "table" then data = {} end
    pcall(ensure_temperature_info, data.system_status)

    local ok_cfg, cfg = pcall(read_dashboard_config)
    if not ok_cfg or type(cfg) ~= "table" then
        cfg = { hidden_cards = {}, aliases = {} }
    end
    data.config = cfg
    data.card_ids = CARD_ID_ORDER

    -- 设备三源合并：DHCP + ARP + WiFi assoclist
    local function safe_collect(fn)
        local ok_c, res = pcall(fn)
        return (ok_c and type(res) == "table") and res or {}
    end
    local sources = {
        dhcp = safe_collect(collect_dhcp_leases),
        arp = safe_collect(collect_arp_entries),
        wifi = safe_collect(collect_wifi_assoclist),
    }
    -- 如果宿主既无 /proc/net/arp 也无 /tmp/dhcp.leases（如容器测试桩），补充 dashboard-core 返回的设备
    if #sources.dhcp == 0 and #sources.arp == 0 and #sources.wifi == 0 and
       type(data.devices) == "table" and type(data.devices.list) == "table" then
        for _, d in ipairs(data.devices.list) do
            local mac = normalize_mac(d.mac)
            if mac then
                sources.dhcp[#sources.dhcp + 1] = {
                    mac = mac,
                    ip = trim(d.ip or ""),
                    hostname = clean_label(d.name or "", 64),
                }
                if d.active then
                    sources.arp[#sources.arp + 1] = {
                        mac = mac,
                        ip = trim(d.ip or ""),
                        flags = "0x2",
                    }
                end
            end
        end
    end

    local merged_devices, active_devices = merge_three_source_devices(sources, cfg.aliases)
    data.device_sources = {
        dhcp_count = #sources.dhcp,
        arp_count = #sources.arp,
        wifi_count = #sources.wifi,
    }
    data.devices = {
        total = #merged_devices,
        active = active_devices,
        list = merged_devices,
    }

    -- 单设备速率计数器（nlbwmon 优先 / nft dashboard_acct 兜底）
    local ok_dt, device_traffic = pcall(collect_device_traffic_counters)
    data.device_traffic = (ok_dt and type(device_traffic) == "table") and device_traffic or {
        available = false, source = "none", reason = "unavailable", counters = {},
    }

    -- OAF 状态与明确降级提示
    local oaf_status = build_oaf_status_data()
    local oaf_installed = oaf_status.oaf_installed == true
    local oaf_running = oaf_status.oaf_running == true

    if type(oaf_status.active_apps) == "table" and #oaf_status.active_apps > 0 then
        local app_src = oaf_running and "oaf" or trim(oaf_status.active_source or "domain-feature")
        local online_apps = {}
        for _, app in ipairs(oaf_status.active_apps) do
            online_apps[#online_apps + 1] = {
                id = tonumber(app.id) or 0,
                name = trim(app.name or ""),
                class = trim(app.class or ""),
                class_label = trim(app.class_label or app.class or ""),
                devices = tonumber(app.devices or 0) or 0,
                last_seen = tonumber(app.last_seen or 0) or 0,
                icon = trim(app.icon or ""),
                time = tonumber(app.time or 0) or 0,
                source = app_src,
            }
        end
        data.online_apps = {
            total = #online_apps,
            list = online_apps,
            source = app_src,
            degraded = not oaf_running,
        }
        data.app_recognition = {
            available = true,
            degraded = not oaf_running,
            oaf_installed = oaf_installed,
            oaf_running = oaf_running,
            source = app_src,
            engine = oaf_running and (trim(oaf_status.engine or "") ~= "" and trim(oaf_status.engine) or "OpenAppFilter") or "dns-heuristic",
            feature_version = trim(oaf_status.current_version or ""),
            class_stats = type(oaf_status.class_stats) == "table" and oaf_status.class_stats or {},
        }
    else
        if type(data.online_apps) == "table" then
            data.online_apps.degraded = not oaf_running
        end
        if type(data.app_recognition) == "table" then
            data.app_recognition.degraded = not oaf_running
            data.app_recognition.oaf_installed = oaf_installed
            data.app_recognition.oaf_running = oaf_running
        end
    end

    local has_fallback_apps = type(data.online_apps) == "table" and type(data.online_apps.list) == "table" and #data.online_apps.list > 0
    local has_domains = type(data.domains) == "table" and type(data.domains.top) == "table" and #data.domains.top > 0
    local has_realtime = (type(data.realtime_urls) == "table" and type(data.realtime_urls.list) == "table" and #data.realtime_urls.list > 0)
        or (type(data.domains) == "table" and type(data.domains.realtime) == "table" and #data.domains.realtime > 0)

    local oaf_msg = ""
    if not oaf_installed then
        if has_fallback_apps or has_domains or has_realtime then
            oaf_msg = "未安装 OpenAppFilter (OAF)，已自动降级为 DNS/连接跟踪启发式模式"
        else
            oaf_msg = "未安装 OpenAppFilter (OAF) 且未检测到可用 DNS/连接日志，应用与域名识别不可用"
        end
    elseif not oaf_running then
        oaf_msg = "OpenAppFilter (OAF) 未运行，当前使用 DNS/连接跟踪降级数据"
    end

    data.oaf_status = {
        installed = oaf_installed,
        running = oaf_running,
        degraded = not oaf_running,
        mode = oaf_running and "oaf-dpi" or ((has_fallback_apps or has_domains or has_realtime) and "dns-heuristic" or "unavailable"),
        message = oaf_msg,
    }

    if type(data.domains) == "table" then
        data.domains.degraded = not oaf_running
        data.domains.oaf_installed = oaf_installed
        data.domains.degraded_message = not oaf_installed and (
            has_domains and "未装 OAF · DNS日志降级" or "未安装 OAF 且无可用 DNS 查询日志，热门域名不可用"
        ) or ""
    end

    if type(data.realtime_urls) == "table" then
        data.realtime_urls.degraded = not oaf_running
        data.realtime_urls.oaf_installed = oaf_installed
        data.realtime_urls.degraded_message = not oaf_installed and (
            has_realtime and "未装 OAF · 连接跟踪降级" or "未安装 OAF 且无连接跟踪域名映射，实时域名不可用"
        ) or ""
    end

    return data
end

local function get_enriched_databus()
    -- Any failure in core fetch / fallback / enrich must degrade, never 500:
    -- v0.3.1 shipped an unguarded path where one throw killed the whole page.
    local ok_fetch, data = pcall(fetch_dashboard_core_databus)
    if not ok_fetch or type(data) ~= "table" then
        local ok_fb, fallback = pcall(build_fallback_databus)
        data = (ok_fb and type(fallback) == "table") and fallback or {
            code = 0, timestamp = os.time(), degraded = true,
            degraded_reason = "dashboard-core unavailable, minimal fallback",
            status = {}, network_status = {}, system_status = {},
            interface_traffic = {}, domains = { top = {}, recent = {}, realtime = {} },
            realtime_urls = { total = 0, list = {} },
            online_apps = { total = 0, list = {} },
            devices = { total = 0, active = 0, list = {} },
        }
        if not ok_fetch then
            data.degraded = true
            data.degraded_reason = "core fetch error, Lua fallback databus"
        end
    end
    local ok_enrich, enriched = pcall(enrich_databus, data)
    if ok_enrich and type(enriched) == "table" then
        return enriched, nil
    end
    data.degraded = true
    data.degraded_reason = "enrich failed, raw databus returned"
    if type(data.config) ~= "table" then
        data.config = { hidden_cards = {}, aliases = {} }
    end
    data.card_ids = CARD_ID_ORDER
    for _, key in ipairs({ "status", "network_status", "system_status", "interface_traffic" }) do
        if type(data[key]) ~= "table" then data[key] = {} end
    end
    if type(data.devices) ~= "table" then data.devices = { total = 0, active = 0, list = {} } end
    if type(data.online_apps) ~= "table" then data.online_apps = { total = 0, list = {} } end
    if type(data.domains) ~= "table" then data.domains = { top = {}, recent = {}, realtime = {} } end
    if type(data.realtime_urls) ~= "table" then data.realtime_urls = { total = 0, list = {} } end
    return data, nil
end

local function api_databus()
    local data, err = get_enriched_databus()
    if not data then
        return write_json(err, 503, "Service Unavailable")
    end
    return write_json(data)
end

local function build_compat_netinfo(databus)
    local status = type(databus.status) == "table" and databus.status or {}
    local network = type(databus.network_status) == "table" and databus.network_status or {}
    local lan = type(network.lan) == "table" and network.lan or {}
    local wan = type(network.wan) == "table" and network.wan or {}
    local online = status.online and true or false

    local internet = trim(status.internet or "")
    if internet == "" then
        local network_internet = tonumber(network.internet)
        if network_internet == 0 then
            internet = "up"
        elseif network_internet == 1 then
            internet = "down"
        else
            internet = online and "up" or "down"
        end
    end

    return {
        wanStatus = (internet == "up" or online) and "up" or "down",
        wanIp = wan.ip or "",
        wanIpv6 = wan.ipv6 or "",
        lanIp = lan.ip or "",
        dns = wan.dns or lan.dns or {},
        network_uptime_raw = tonumber(network.uptime_raw or network.network_uptime_raw or 0) or 0,
        connCount = tonumber(status.conn_count or status.connCount or 0) or 0,
        interfaceName = network.interface or "",
        gateway = wan.gateway or "",
        linkUp = status.link_up and true or false,
        routeReady = status.route_ready and true or false,
        probeOk = status.probe_ok and true or false,
        onlineReason = status.online_reason or network.online_reason or "",
    }
end

local function build_compat_payload(endpoint, databus)
    if endpoint == "sysinfo" then
        return type(databus.system_status) == "table" and databus.system_status or {}
    elseif endpoint == "netinfo" then
        return build_compat_netinfo(databus)
    elseif endpoint == "traffic" then
        return type(databus.interface_traffic) == "table" and databus.interface_traffic or {}
    elseif endpoint == "devices" then
        local devices = databus.devices
        if type(devices) == "table" and type(devices.list) == "table" then
            return devices.list
        end
        return type(devices) == "table" and devices or {}
    elseif endpoint == "domains" then
        local domains = type(databus.domains) == "table" and databus.domains or {}
        if domains.realtime == nil and type(databus.realtime_urls) == "table" then
            local realtime = {}
            for _, item in ipairs(databus.realtime_urls.list or {}) do
                realtime[#realtime + 1] = {
                    domain = item.domain,
                    count = tonumber(item.count or item.hits or 0) or 0,
                }
            end
            domains.realtime = realtime
            domains.realtime_source = databus.realtime_urls.source or domains.realtime_source or "dashboard-core"
        end
        return domains
    end
    return databus
end

local function api_backend_compat(endpoint)
    local data, err = get_enriched_databus()
    if not data then
        return write_json(err, 503, "Service Unavailable")
    end
    return write_json(build_compat_payload(endpoint, data))
end

local function api_config()
    local method = http.getenv("REQUEST_METHOD") or "GET"
    if method == "GET" then
        local ok_rc, cfg_now = pcall(read_dashboard_config)
        return write_json({
            code = 0,
            config = (ok_rc and type(cfg_now) == "table") and cfg_now or { hidden_cards = {}, aliases = {} },
            card_ids = CARD_ID_ORDER,
        })
    elseif method == "POST" then
        local body = http.content() or ""
        if #body > 32768 then
            return write_json({ code = 413, error = "Payload too large" }, 413, "Payload Too Large")
        end
        local ok_body, parsed = pcall(jsonc.parse, body)
        if not ok_body then parsed = nil end
        if type(parsed) ~= "table" then
            return write_json({ code = 400, error = "Invalid JSON body" }, 400, "Bad Request")
        end
        local updated, err = update_dashboard_config(parsed)
        if not updated then
            return write_json({ code = 400, error = err or "Failed to update config" }, 400, "Bad Request")
        end
        return write_json({
            code = 0,
            config = updated,
            card_ids = CARD_ID_ORDER,
        })
    else
        return write_json({ code = 405, error = "Method Not Allowed" }, 405, "Method Not Allowed")
    end
end

local LOCAL_API = {
    sysinfo = function() return api_backend_compat("sysinfo") end,
    netinfo = function() return api_backend_compat("netinfo") end,
    traffic = function() return api_backend_compat("traffic") end,
    devices = function() return api_backend_compat("devices") end,
    domains = function() return api_backend_compat("domains") end,
    databus = api_databus,
    backend = api_databus,
    common = api_databus,
    config = api_config,
    oaf = function()
        local path = http.getenv("PATH_INFO") or http.getenv("REQUEST_URI") or ""
        local sub = path:match("/dashboard/api/oaf/([^/?#]+)")
        local ok, oaf = pcall(require, "luci.controller.api.oaf")
        if ok and oaf then
            if sub == "status" and type(oaf.action_status) == "function" then
                return oaf.action_status()
            elseif sub == "upload" and type(oaf.action_upload) == "function" then
                return oaf.action_upload()
            end
        end
        return write_json({ error = "OAF endpoint not found", success = false }, 404, "Not Found")
    end,
}

M.dashboard_dispatch = function()
    local d = require "luci.dispatcher"
    local uri = http.getenv("REQUEST_URI") or ""
    local path_info = http.getenv("PATH_INFO") or ""
    local effective_path = path_info ~= "" and path_info or uri
    local is_api_path = effective_path:find("/dashboard/api", 1, true) ~= nil
        or uri:find("/dashboard/api", 1, true) ~= nil
    local endpoint = effective_path:match("/dashboard/api/([^/?#]+)")
        or uri:match("/dashboard/api/([^/?#]+)")

    local ok_sess, sid, session_values = pcall(check_session)
    if not ok_sess then sid, session_values = nil, nil end

    if is_api_path then
        if not sid or not session_values then
            return write_json({ error = "Forbidden", code = -1001 }, 403, "Forbidden")
        end

        if not endpoint then
            return write_json({ error = "Not found", code = 404 }, 404, "Not Found")
        end

        local method = http.getenv("REQUEST_METHOD") or "GET"
        local is_write = (method ~= "GET" and method ~= "HEAD")
        if method ~= "GET" and method ~= "POST" then
            return write_json({ error = "Method Not Allowed", code = 405 }, 405, "Method Not Allowed")
        end
        if is_write and endpoint ~= "config" and endpoint ~= "oaf" then
            return write_json({ error = "Method Not Allowed", code = 405 }, 405, "Method Not Allowed")
        end

        local ok_csrf, csrf_ok, csrf_err = pcall(verify_csrf_and_origin, session_values, is_write)
        if not ok_csrf then csrf_ok, csrf_err = false, "csrf check failed" end
        if not csrf_ok then
            return write_json({ error = "Forbidden: " .. tostring(csrf_err), code = -1002 }, 403, "Forbidden")
        end

        local h = LOCAL_API[endpoint]
        if h then
            local ok, err = pcall(h)
            if not ok then
                return write_json({ error = tostring(err), code = 500 }, 500, "Internal Server Error")
            end
        else
            return write_json({ error = "Not found", code = 404 }, 404, "Not Found")
        end
        return
    end

    if not sid or not session_values then
        http.status(403, "Forbidden")
        http.prepare_content("text/plain; charset=utf-8")
        http.write("403 Forbidden: authentication required")
        return
    end

    require("luci.template").render("dashboard/main", {
        prefix = d.build_url("admin", "dashboard"),
        csrf_token = session_values.token or "",
        asset_version = DASHBOARD_VERSION,
    })
end

return M
