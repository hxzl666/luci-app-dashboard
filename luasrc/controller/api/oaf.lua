local nixio = require "nixio"
local fs = require "nixio.fs"
local http = require "luci.http"
local json = require "luci.jsonc"
local util = require "luci.util"
local d = require "luci.dispatcher"

local M = {}

local FEATURE_ROOT = "/etc/appfilter"
local FEATURE_FILE = FEATURE_ROOT .. "/feature.cfg"
local FEATURE_LINK = "/tmp/feature.cfg"
local VERSION_FILE = FEATURE_ROOT .. "/version.txt"
local FEATURE_DEFAULT_DIR = "/usr/share/luci-app-dashboard/oaf-default"
local FEATURE_DEFAULT_FILE = FEATURE_DEFAULT_DIR .. "/feature.cfg"
local ICON_DIR = "/www/luci-static/resources/app_icons"
local TMP_ROOT = "/tmp/oaf-upload"
local TMP_UPLOAD_FILE = TMP_ROOT .. "/upload.pkg"
local TMP_BUNDLE_FILE = TMP_ROOT .. "/bundle.tgz"
local TMP_STAGE_DIR = TMP_ROOT .. "/stage"
local TMP_PAYLOAD_DIR = TMP_ROOT .. "/payload"
local STATUS_CACHE_FILE = "/tmp/luci-dashboard-oaf-status.json"
local STATUS_LOCK_FILE = "/tmp/luci-dashboard-oaf-status.lock"
local UPLOAD_LOCK_FILE = "/tmp/luci-dashboard-oaf-upload.lock"
local STATUS_CACHE_TTL = 4
local STATUS_STALE_MAX = 30
local MAX_SIZE = 32 * 1024 * 1024
local ACTIVE_WINDOW = 3600
local DEFAULT_FEATURE_VERSION = "v25.9.29"

local HAS_TIMEOUT_BIN = fs.access("/usr/bin/timeout") and true or false

-- 固定只读外部命令白名单：禁止拼接任何外部参数
local FIXED_READ_COMMANDS = {
    logread_sbin = "/sbin/logread -l 6000",
    logread_usr = "/usr/sbin/logread -l 6000",
    conntrack = "/usr/sbin/conntrack -L",
}

-- 固定解压与重载命令白名单：路径全部为常量，禁止拼接用户文件名
local FIXED_UNZIP_COMMANDS = {
    "/usr/bin/unzip -oq /tmp/oaf-upload/upload.pkg -d /tmp/oaf-upload/stage",
    "/bin/busybox unzip -o /tmp/oaf-upload/upload.pkg -d /tmp/oaf-upload/stage",
    "/usr/bin/bsdtar -xf /tmp/oaf-upload/upload.pkg -C /tmp/oaf-upload/stage",
}

local FIXED_UNTAR_COMMANDS = {
    "/bin/tar -xzf /tmp/oaf-upload/bundle.tgz -C /tmp/oaf-upload/payload",
    "/bin/busybox tar -xzf /tmp/oaf-upload/bundle.tgz -C /tmp/oaf-upload/payload",
}

local FIXED_RELOAD_COMMANDS = {
    "/usr/bin/killall -SIGUSR1 oafd",
    "/etc/init.d/appfilter restart",
    "/etc/init.d/oaf restart",
}

local function trim(value)
    return tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function path_exists(path)
    return path and fs.access(path) and true or false
end

local function ensure_dir(path)
    if not path or path == "" then
        return false
    end
    if fs.mkdirr then
        return fs.mkdirr(path) and true or path_exists(path)
    end
    local current = ""
    for part in tostring(path):gmatch("[^/]+") do
        current = current .. "/" .. part
        if not path_exists(current) then
            fs.mkdir(current)
        end
    end
    return path_exists(path)
end

local function remove_tree(root, depth)
    local level = depth or 0
    if not root or level > 8 then
        return
    end
    local st = fs.lstat(root)
    if not st then
        return
    end
    if st.type == "dir" then
        local iter = fs.dir(root)
        if iter then
            for entry in iter do
                if entry ~= "." and entry ~= ".." then
                    remove_tree(root .. "/" .. entry, level + 1)
                end
            end
        end
        fs.rmdir(root)
    else
        fs.unlink(root)
    end
end

local function cleanup_tmp()
    remove_tree(TMP_ROOT, 0)
end

local function copy_regular_file(src, dst)
    local st = fs.lstat(src)
    if not st or st.type ~= "reg" then
        return false
    end
    local dst_st = fs.lstat(dst)
    if dst_st and dst_st.type == "lnk" then
        return false
    end
    local rfd = io.open(src, "rb")
    if not rfd then
        return false
    end
    local wfd = io.open(dst, "wb")
    if not wfd then
        rfd:close()
        return false
    end
    while true do
        local chunk = rfd:read(65536)
        if not chunk then
            break
        end
        wfd:write(chunk)
    end
    rfd:close()
    wfd:close()
    return true
end

local function wrap_with_timeout(cmd, seconds)
    local sec = math.max(1, math.floor(tonumber(seconds) or 2))
    if HAS_TIMEOUT_BIN then
        return "/usr/bin/timeout " .. tostring(sec) .. " " .. cmd .. " 2>/dev/null"
    end
    return cmd .. " 2>/dev/null"
end

local function open_fixed_read_pipe(key, timeout_sec)
    local base_cmd = FIXED_READ_COMMANDS[key]
    if not base_cmd then
        return nil
    end
    return io.popen(wrap_with_timeout(base_cmd, timeout_sec or 2), "r")
end

local function run_fixed_command_list(cmd_list, timeout_sec)
    for _, base_cmd in ipairs(cmd_list) do
        local full_cmd
        if HAS_TIMEOUT_BIN then
            full_cmd = "/usr/bin/timeout " .. tostring(math.max(1, tonumber(timeout_sec) or 5)) .. " " .. base_cmd .. " >/dev/null 2>&1"
        else
            full_cmd = base_cmd .. " >/dev/null 2>&1"
        end
        local rc = os.execute(full_cmd)
        if rc == 0 or rc == true then
            return true
        end
    end
    return false
end

local function try_acquire_lock(lock_path)
    local ok_open, fd = pcall(function()
        return nixio.open(lock_path, nixio.open_flags("creat", "wronly"), 384)
    end)
    if not ok_open or not fd then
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

local function read_cached_status(max_age)
    local st = fs.stat(STATUS_CACHE_FILE)
    if not st or not st.mtime then
        return nil
    end
    local age = os.time() - (tonumber(st.mtime) or 0)
    if age < 0 or age > max_age then
        return nil
    end
    local raw = fs.readfile(STATUS_CACHE_FILE)
    if not raw or raw == "" then
        return nil
    end
    local parsed = json.parse(raw)
    if type(parsed) == "table" then
        return parsed
    end
    return nil
end

local function write_cached_status(payload)
    local tmp_file = STATUS_CACHE_FILE .. ".tmp." .. tostring(nixio.getpid())
    local encoded = json.stringify(payload)
    if encoded and fs.writefile(tmp_file, encoded) then
        fs.rename(tmp_file, STATUS_CACHE_FILE)
    else
        fs.unlink(tmp_file)
    end
end

local function read_first_line(path)
    local fp = io.open(path, "r")
    if not fp then
        return nil
    end
    local line = fp:read("*l")
    fp:close()
    return line
end

local function stat_size(path)
    local st = fs.stat(path)
    if st and st.size then
        return tonumber(st.size) or 0
    end
    return 0
end

local function call_appfilter(method, payload)
    local ok, response = pcall(util.ubus, "appfilter", method, payload or {})
    if ok and type(response) == "table" then
        return response
    end
    return nil
end

local function unwrap_response(resp)
    if type(resp) ~= "table" then
        return {}
    end
    if type(resp.data) == "table" then
        return resp.data
    end
    return resp
end

local function extract_list(resp, ...)
    local data = unwrap_response(resp)
    for _, key in ipairs({...}) do
        if type(data[key]) == "table" then
            return data[key]
        end
    end
    if data[1] ~= nil then
        return data
    end
    return {}
end

local function parse_version_string(raw)
    return tostring(raw or ""):match("(%d+%.%d+%.%d+)") or ""
end

local function split_version(raw)
    local parts = {}
    for num in tostring(raw or ""):gmatch("(%d+)") do
        parts[#parts + 1] = tonumber(num) or 0
    end
    return parts
end

local function compare_versions(left, right)
    local lhs = split_version(left)
    local rhs = split_version(right)
    local max_len = math.max(#lhs, #rhs)

    for i = 1, max_len do
        local a = lhs[i] or 0
        local b = rhs[i] or 0
        if a < b then
            return -1
        end
        if a > b then
            return 1
        end
    end

    return 0
end

local blocked_file_suffixes = {
    cfg = true, conf = true, css = true, dat = true, eot = true, gz = true,
    ipk = true, js = true, json = true, ko = true, list = true, lock = true,
    log = true, lua = true, map = true, pid = true, rules = true, sh = true,
    so = true, tar = true, tmp = true, ttf = true, txt = true, woff = true,
    woff2 = true, zip = true,
}

local syslog_facilities = {
    auth = true, authpriv = true, cron = true, daemon = true, kern = true,
    kernel = true, local0 = true, local1 = true, local2 = true, local3 = true,
    local4 = true, local5 = true, local6 = true, local7 = true, mail = true,
    news = true, syslog = true, user = true, uucp = true,
}

local syslog_levels = {
    alert = true, crit = true, debug = true, emerg = true, err = true,
    error = true, info = true, notice = true, warn = true, warning = true,
}

local function is_blocked_domain_token(domain)
    local first = domain:match("^([^.]+)%.")
    local last = domain:match("%.([^.]+)$")

    if not last then
        return true
    end
    if blocked_file_suffixes[last] then
        return true
    end
    if first and syslog_facilities[first] and syslog_levels[last] then
        return true
    end

    return false
end

local function normalize_domain(value)
    local domain = trim(value):lower()
    if domain == "" then
        return nil
    end

    domain = domain:gsub("^https?://", "")
    domain = domain:gsub("^%*%.", "")
    domain = domain:gsub("/.*$", "")
    domain = domain:gsub(":.*$", "")
    domain = domain:gsub("%.+$", "")

    if domain == "" or not domain:match("[%a]") then
        return nil
    end
    if domain:match("^%d+%.%d+%.%d+%.%d+$") then
        return nil
    end
    if not domain:match("^[%w%-%.]+$") or not domain:match("%.") then
        return nil
    end

    for label in domain:gmatch("[^.]+") do
        if label == "" or label:match("^%-") or label:match("%-$") then
            return nil
        end
    end

    if is_blocked_domain_token(domain) then
        return nil
    end
    if domain:match("in%-addr%.arpa$") or domain == "localhost" then
        return nil
    end

    return domain
end

local function extract_domains_from_line(line)
    local results = {}
    local seen = {}
    local raw = tostring(line or "")
    local patterns = {
        "query[%[%]%w]*%s+([%w%-%.]+)%s+from",
        "reply%s+([%w%-%.]+)%s+is",
        "cached%s+([%w%-%.]+)%s+is",
        "host=([%w%-%.]+)",
        "sni=([%w%-%.]+)",
    }

    for _, pattern in ipairs(patterns) do
        for candidate in raw:gmatch(pattern) do
            local domain = normalize_domain(candidate)
            if domain and not seen[domain] then
                seen[domain] = true
                results[#results + 1] = domain
            end
        end
    end

    return results
end

local function table_count(map)
    local total = 0
    for _ in pairs(map or {}) do
        total = total + 1
    end
    return total
end

local function normalize_host_rule(value)
    local host = trim(value):lower()
    if host == "" then
        return nil
    end

    host = host:gsub("^https?://", "")
    host = host:gsub("^%.+", "")
    host = host:gsub("/.*$", "")
    host = host:gsub(":.*$", "")
    host = host:gsub("%s+", "")
    host = host:gsub("%.+$", "")

    if host == "" or host == "*" or host == "-" then
        return nil
    end
    if host:find("%?") or host:find("%^") then
        return nil
    end
    if host:match("^%d+%.%d+%.%d+%.%d+$") then
        return nil
    end
    if not host:match("[%a]") then
        return nil
    end

    return host
end

local function parse_host_rules(blob)
    local hosts = {}
    local seen = {}
    local raw_blob = tostring(blob or "")

    for rule in raw_blob:gmatch("[^,]+") do
        local fields = {}
        local start_at = 1
        while true do
            local idx = rule:find(";", start_at, true)
            if not idx then
                fields[#fields + 1] = rule:sub(start_at)
                break
            end
            fields[#fields + 1] = rule:sub(start_at, idx - 1)
            start_at = idx + 1
        end

        local host_field = trim(fields[4] or "")
        if host_field ~= "" then
            for token in host_field:gmatch("[^|]+") do
                local host = normalize_host_rule(token)
                if host and not seen[host] then
                    seen[host] = true
                    hosts[#hosts + 1] = host
                end
            end
        end
    end

    return hosts
end

local function domain_matches_host(domain, host)
    local normalized_domain = normalize_domain(domain)
    local normalized_host = normalize_host_rule(host)

    if not normalized_domain or not normalized_host then
        return false, 0
    end

    if normalized_host:find("*", 1, true) then
        local wildcard = "^" .. normalized_host:gsub("([%^%$%(%)%%%.%[%]%+%-%?])", "%%%1"):gsub("%*", ".*") .. "$"
        if normalized_domain:match(wildcard) then
            return true, 200 + #normalized_host
        end
    end

    if normalized_domain == normalized_host then
        return true, 300 + #normalized_host
    end

    if #normalized_domain > #normalized_host then
        if normalized_domain:sub(-(#normalized_host + 1)) == "." .. normalized_host then
            return true, 250 + #normalized_host
        end
    end

    if normalized_domain:find(normalized_host, 1, true) then
        return true, 100 + #normalized_host
    end

    return false, 0
end

local function parse_feature_catalog(path)
    local catalog = {
        path = path,
        version = "",
        format = "",
        app_count = 0,
        apps = {},
        classes = {},
        matchable_apps = {},
    }

    if not path or not path_exists(path) then
        return catalog
    end

    local fp = io.open(path, "r")
    if not fp then
        return catalog
    end

    local current_class = nil
    local current_label = nil

    while true do
        local raw = fp:read("*l")
        if not raw then
            break
        end

        local line = trim(raw)
        if line ~= "" then
            local version = line:match("^#version%s+(.+)$")
            if version then
                catalog.version = trim(version)
            else
                local format = line:match("^#format%s+(.+)$")
                if format then
                    catalog.format = trim(format)
                else
                    local class_code, _, class_label = line:match("^#class%s+([%w_%-]+)%s+(%d+)%s+(.+)$")
                    if class_code then
                        current_class = trim(class_code)
                        current_label = trim(class_label or class_code)
                        catalog.classes[current_class] = current_label
                    elseif current_class and not line:match("^#") then
                        local app_id, app_name, rule_blob = line:match("^(%d+)%s+([^:]+):%[(.*)%]%s*$")
                        if not app_id then
                            app_id, app_name = line:match("^(%d+)%s+([^:]+):")
                            rule_blob = ""
                        end
                        if app_id and app_name then
                            local id = tonumber(app_id)
                            if id then
                                local host_rules = parse_host_rules(rule_blob)
                                local app_entry = {
                                    id = id,
                                    name = trim(app_name),
                                    class = current_class,
                                    class_label = current_label or current_class,
                                    host_rules = host_rules,
                                }
                                catalog.apps[id] = app_entry
                                catalog.app_count = catalog.app_count + 1
                                if #host_rules > 0 then
                                    catalog.matchable_apps[#catalog.matchable_apps + 1] = app_entry
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    fp:close()
    return catalog
end

local function load_feature_catalog()
    local candidates = {
        FEATURE_FILE,
        FEATURE_LINK,
        FEATURE_ROOT .. "/feature_cn.cfg",
        FEATURE_DEFAULT_FILE,
    }

    for _, candidate in ipairs(candidates) do
        if path_exists(candidate) then
            return parse_feature_catalog(candidate)
        end
    end

    return parse_feature_catalog(nil)
end

local function detect_oaf_environment()
    local raw_status = call_appfilter("get_oaf_status", {})
    local has_ubus = type(raw_status) == "table"
    local data = has_ubus and (raw_status.data or raw_status) or {}
    local proc_ver = parse_version_string(read_first_line("/proc/sys/oaf/version"))
    local engine_version = parse_version_string(data.engine_version)
    if engine_version == "" then
        engine_version = proc_ver
    end
    local plugin_version = trim(data.version or "")
    local has_bins = path_exists("/proc/sys/oaf") or path_exists("/usr/bin/oafd") or path_exists("/etc/init.d/appfilter") or path_exists("/etc/init.d/oaf")
    local installed = has_ubus or (proc_ver ~= "") or has_bins
    local running = has_ubus and (tonumber(data.engine_status or data.enable or 0) == 1)

    return {
        installed = installed,
        running = running,
        engine_version = engine_version,
        plugin_version = plugin_version,
        raw = data,
    }
end

M.detect_oaf_environment = detect_oaf_environment

local function collect_device_macs()
    local macs = {}
    local seen = {}
    local visit_devs = {}

    local visit_raw = call_appfilter("visit_list", {})
    if visit_raw then
        visit_devs = extract_list(visit_raw, "dev_list", "client_list", "devices")
        for _, device in ipairs(visit_devs) do
            local m = (device.mac or device.mac_addr or ""):upper()
            if m ~= "" and not seen[m] then
                seen[m] = true
                macs[#macs + 1] = m
            end
        end
    end

    if #macs == 0 then
        local dev_raw = call_appfilter("dev_list", {}) or call_appfilter("get_client_list", {})
        if dev_raw then
            local list = extract_list(dev_raw, "dev_list", "client_list", "devices")
            for _, dev in ipairs(list) do
                local m = (dev.mac or dev.mac_addr or ""):upper()
                if m ~= "" and not seen[m] then
                    seen[m] = true
                    macs[#macs + 1] = m
                end
            end
        end
    end

    return macs, visit_devs
end

local function icon_url_for(app_id)
    local path = ICON_DIR .. "/" .. tostring(app_id) .. ".png"
    if path_exists(path) then
        return "/luci-static/resources/app_icons/" .. tostring(app_id) .. ".png"
    end
    return "/luci-static/resources/app_icons/default.png"
end

local function collect_dnsmasq_activity()
    local domains = {}
    local ip_map = {}

    local pipe
    if path_exists("/sbin/logread") then
        pipe = open_fixed_read_pipe("logread_sbin", 2)
    elseif path_exists("/usr/sbin/logread") then
        pipe = open_fixed_read_pipe("logread_usr", 2)
    end
    if not pipe then
        return domains, ip_map
    end

    local function record_ip_domain(ip, domain)
        if trim(ip) == "" or not domain then
            return
        end
        local bucket = ip_map[ip]
        if not bucket then
            bucket = {}
            ip_map[ip] = bucket
        end
        bucket[domain] = (bucket[domain] or 0) + 1
    end

    local line_count = 0
    for line in pipe:lines() do
        line_count = line_count + 1
        if line_count > 6500 then
            break
        end
        local raw = tostring(line or "")
        if raw:lower():find("dnsmasq", 1, true) then
            local extracted = extract_domains_from_line(raw)
            for _, domain in ipairs(extracted) do
                domains[#domains + 1] = domain
            end

            local reply_domain, reply_ip = raw:match("reply%s+([%w%-%.]+)%s+is%s+([%d%.]+)")
            if not reply_domain then
                reply_domain, reply_ip = raw:match("cached%s+([%w%-%.]+)%s+is%s+([%d%.]+)")
            end
            local normalized = normalize_domain(reply_domain)
            if normalized and reply_ip then
                record_ip_domain(reply_ip, normalized)
            end
        end
    end

    pipe:close()
    return domains, ip_map
end

local function collect_conntrack_domain_rows(ip_map, limit)
    local rows = {}
    if type(ip_map) ~= "table" or next(ip_map) == nil then
        return rows
    end

    local handle = io.open("/proc/net/nf_conntrack", "r") or io.open("/proc/net/ip_conntrack", "r")
    local is_pipe = false
    if not handle and path_exists("/usr/sbin/conntrack") then
        handle = open_fixed_read_pipe("conntrack", 2)
        is_pipe = true
    end
    if not handle then
        return rows
    end

    local counts = {}
    local last_seen = {}
    local domain_clients = {}
    local seq = 0
    local line_count = 0

    for line in handle:lines() do
        line_count = line_count + 1
        if line_count > 8000 then
            break
        end
        local raw = tostring(line or "")
        local dst_ip = raw:match("dst=([%d%.]+)")
        local src_ip = raw:match("src=([%d%.]+)")
        local bucket = dst_ip and ip_map[dst_ip] or nil

        if bucket then
            local best_domain = nil
            local best_weight = -1
            for domain, weight in pairs(bucket) do
                local score = tonumber(weight) or 0
                if score > best_weight then
                    best_weight = score
                    best_domain = domain
                end
            end

            if best_domain then
                counts[best_domain] = (counts[best_domain] or 0) + 1
                seq = seq + 1
                last_seen[best_domain] = seq

                if src_ip and src_ip ~= "" then
                    local clients = domain_clients[best_domain]
                    if not clients then
                        clients = {}
                        domain_clients[best_domain] = clients
                    end
                    clients[src_ip] = true
                end
            end
        end
    end

    handle:close()

    for domain, count in pairs(counts) do
        rows[#rows + 1] = {
            domain = domain,
            count = count,
            devices = table_count(domain_clients[domain]),
            _last_seen = last_seen[domain] or 0,
        }
    end

    table.sort(rows, function(a, b)
        if (a.count or 0) == (b.count or 0) then
            return (a._last_seen or 0) > (b._last_seen or 0)
        end
        return (a.count or 0) > (b.count or 0)
    end)

    local max_rows = math.max(1, tonumber(limit) or 20)
    while #rows > max_rows do
        table.remove(rows)
    end
    for _, row in ipairs(rows) do
        row._last_seen = nil
    end
    local _ = is_pipe
    return rows
end

local function build_domain_rows_from_list(domains, limit)
    local rows = {}
    local counts = {}
    local last_seen = {}

    for idx, domain in ipairs(domains or {}) do
        local normalized = normalize_domain(domain)
        if normalized then
            counts[normalized] = (counts[normalized] or 0) + 1
            last_seen[normalized] = idx
        end
    end

    for domain, count in pairs(counts) do
        rows[#rows + 1] = {
            domain = domain,
            count = count,
            devices = 0,
            _last_seen = last_seen[domain] or 0,
        }
    end

    table.sort(rows, function(a, b)
        if (a.count or 0) == (b.count or 0) then
            return (a._last_seen or 0) > (b._last_seen or 0)
        end
        return (a.count or 0) > (b.count or 0)
    end)

    local max_rows = math.max(1, tonumber(limit) or 20)
    while #rows > max_rows do
        table.remove(rows)
    end
    for _, row in ipairs(rows) do
        row._last_seen = nil
    end

    return rows
end

local function collect_realtime_domain_rows(limit)
    local domains, ip_map = collect_dnsmasq_activity()
    local rows = collect_conntrack_domain_rows(ip_map, limit or 30)
    local source = "conntrack+dnsmasq"

    if #rows == 0 then
        rows = build_domain_rows_from_list(domains, limit or 30)
        if #rows > 0 then
            source = "dnsmasq-logread"
        else
            source = "none"
        end
    end

    return rows, source
end

local function match_domain_to_app(domain, catalog)
    local best_app = nil
    local best_score = -1
    local normalized = normalize_domain(domain)

    if not normalized then
        return nil
    end

    for _, app in ipairs(catalog.matchable_apps or {}) do
        for _, host_rule in ipairs(app.host_rules or {}) do
            local hit, score = domain_matches_host(normalized, host_rule)
            if hit and score > best_score then
                best_app = app
                best_score = score
            end
        end
    end

    return best_app
end

local function collect_realtime_feature_overview(catalog)
    local rows, domain_source = collect_realtime_domain_rows(40)
    if #rows == 0 then
        return {}, {}, domain_source, 0
    end

    local apps = {}
    local by_app = {}
    local class_totals = {}

    for _, row in ipairs(rows) do
        local domain = normalize_domain(row.domain)
        local app = domain and match_domain_to_app(domain, catalog) or nil
        if app then
            local app_id = tonumber(app.id) or 0
            local hits = tonumber(row.count) or 1
            if hits < 1 then
                hits = 1
            end

            local entry = by_app[app_id]
            if not entry then
                entry = {
                    id = app_id,
                    name = trim(app.name or tostring(app_id)),
                    class = trim(app.class or ""),
                    class_label = trim(app.class_label or app.class or ""),
                    hits = 0,
                    time = 0,
                    devices = 0,
                    latest_time = os.time(),
                    last_seen = 0,
                    icon = icon_url_for(app_id),
                    source = "domain-feature",
                }
                by_app[app_id] = entry
                apps[#apps + 1] = entry
            end

            entry.hits = entry.hits + hits
            entry.time = entry.hits
            entry.devices = math.max(entry.devices or 0, tonumber(row.devices) or 0)

            local class_key = entry.class_label ~= "" and entry.class_label or entry.class
            if class_key ~= "" then
                local class_entry = class_totals[class_key]
                if not class_entry then
                    class_entry = {
                        key = class_key,
                        name = class_key,
                        time = 0,
                    }
                    class_totals[class_key] = class_entry
                end
                class_entry.time = class_entry.time + hits
            end
        end
    end

    table.sort(apps, function(a, b)
        if (a.hits or 0) == (b.hits or 0) then
            return (a.name or "") < (b.name or "")
        end
        return (a.hits or 0) > (b.hits or 0)
    end)
    while #apps > 8 do
        table.remove(apps)
    end

    local class_stats = {}
    for _, item in pairs(class_totals) do
        class_stats[#class_stats + 1] = item
    end
    table.sort(class_stats, function(a, b)
        return (a.time or 0) > (b.time or 0)
    end)
    while #class_stats > 6 do
        table.remove(class_stats)
    end

    return apps, class_stats, domain_source, #rows
end

local function collect_usage_overview(catalog)
    local now = os.time()
    local macs, visit_devices = collect_device_macs()
    local recent_apps = {}
    for _, device in ipairs(visit_devices) do
        if type(device) == "table" then
            local device_mac = trim((device.mac or device.mac_addr or "")):upper()
            for _, visit in ipairs(device.visit_info or device.visits or device.app_list or {}) do
                local app_id = tonumber(visit.appid or visit.id)
                local app_info = app_id and catalog.apps[app_id] or nil
                if app_info then
                    local entry = recent_apps[app_id] or {
                        id = app_id,
                        name = app_info.name,
                        class = app_info.class,
                        class_label = app_info.class_label,
                        latest_time = 0,
                        devices = 0,
                        _device_seen = {},
                    }

                    local latest_time = tonumber(visit.latest_time or visit.lt or 0) or 0
                    if latest_time > entry.latest_time then
                        entry.latest_time = latest_time
                    end

                    if device_mac ~= "" then
                        if not entry._device_seen[device_mac] then
                            entry._device_seen[device_mac] = true
                            entry.devices = (entry.devices or 0) + 1
                        end
                    else
                        entry.devices = (entry.devices or 0) + 1
                    end

                    if app_id then
                        recent_apps[app_id] = entry
                    end
                end
            end
        end
    end

    local usage_by_app = {}
    local class_totals = {}

    for idx, mac in ipairs(macs) do
        if idx > 32 then
            break
        end
        local visit_time_raw = call_appfilter("dev_visit_time", { mac = mac })
        local visit_time_list = visit_time_raw and extract_list(visit_time_raw, "list", "app_list", "apps") or {}
        for _, item in ipairs(visit_time_list) do
            local app_id = tonumber(item.id)
            local total_time = tonumber(item.t or item.time or item.total_time) or 0
            local app_info = app_id and catalog.apps[app_id] or nil

            if app_id and total_time > 0 then
                local entry = usage_by_app[app_id] or {
                    id = app_id,
                    name = trim(item.name or (app_info and app_info.name) or tostring(app_id)),
                    class = app_info and app_info.class or "",
                    class_label = app_info and app_info.class_label or "",
                    time = 0,
                }

                entry.time = entry.time + total_time
                usage_by_app[app_id] = entry
            end
        end

        local class_time_raw = call_appfilter("app_class_visit_time", { mac = mac })
        local class_time_list = class_time_raw and extract_list(class_time_raw, "class_list", "class_time_list", "classes") or {}
        for _, item in ipairs(class_time_list) do
            local key = trim(item.name or item.type or "")
            local total_time = tonumber(item.visit_time) or 0

            if key ~= "" and total_time > 0 then
                local entry = class_totals[key] or {
                    key = key,
                    name = trim(item.name or key),
                    time = 0,
                }

                entry.time = entry.time + total_time
                class_totals[key] = entry
            end
        end
    end

    if next(class_totals) == nil then
        for _, item in pairs(usage_by_app) do
            local key = trim(item.class_label ~= "" and item.class_label or item.class)
            if key ~= "" and item.time > 0 then
                local entry = class_totals[key] or {
                    key = key,
                    name = key,
                    time = 0,
                }

                entry.time = entry.time + item.time
                class_totals[key] = entry
            end
        end
    end

    local active_apps = {}
    for app_id, item in pairs(recent_apps) do
        local usage = usage_by_app[app_id]
        item.time = usage and usage.time or 0
        item.icon = icon_url_for(app_id)
        item.last_seen = math.max(0, now - (item.latest_time or 0))
        item._device_seen = nil
        active_apps[#active_apps + 1] = item
    end

    table.sort(active_apps, function(a, b)
        if (a.latest_time or 0) == (b.latest_time or 0) then
            if (a.time or 0) == (b.time or 0) then
                return (a.devices or 0) > (b.devices or 0)
            end
            return (a.time or 0) > (b.time or 0)
        end
        return (a.latest_time or 0) > (b.latest_time or 0)
    end)

    local recent_only = {}
    for _, item in ipairs(active_apps) do
        if (item.latest_time or 0) >= (now - ACTIVE_WINDOW) then
            recent_only[#recent_only + 1] = item
        end
    end

    if #recent_only > 0 then
        active_apps = recent_only
    else
        active_apps = {}
        for app_id, item in pairs(usage_by_app) do
            item.icon = icon_url_for(app_id)
            item.devices = recent_apps[app_id] and recent_apps[app_id].devices or 0
            item.last_seen = recent_apps[app_id] and math.max(0, now - (recent_apps[app_id].latest_time or 0)) or nil
            active_apps[#active_apps + 1] = item
        end

        table.sort(active_apps, function(a, b)
            return (a.time or 0) > (b.time or 0)
        end)
    end

    while #active_apps > 8 do
        table.remove(active_apps)
    end

    local class_stats = {}
    for _, item in pairs(class_totals) do
        class_stats[#class_stats + 1] = item
    end

    table.sort(class_stats, function(a, b)
        return (a.time or 0) > (b.time or 0)
    end)

    while #class_stats > 6 do
        table.remove(class_stats)
    end

    return active_apps, class_stats
end

local function walk_tree(root, max_depth, visit)
    local function step(dir, depth)
        if depth > max_depth then
            return
        end
        local iter = fs.dir(dir)
        if not iter then
            return
        end
        for entry in iter do
            if entry ~= "." and entry ~= ".." then
                local full = dir .. "/" .. entry
                local st = fs.lstat(full)
                if st and st.type ~= "lnk" then
                    visit(full, entry, st)
                    if st.type == "dir" then
                        step(full, depth + 1)
                    end
                end
            end
        end
    end
    step(root, 0)
end

local function find_archive_candidate(dir, engine_version)
    local normal = {}
    local compat = {}

    walk_tree(dir, 5, function(full, _, st)
        if st.type == "reg" then
            local lower = full:lower()
            if lower:match("%.bin$") or lower:match("%.tar%.gz$") or lower:match("%.tgz$") then
                if lower:match("compat%.bin$") or lower:match("compat%.tar%.gz$") or lower:match("compat%.tgz$") then
                    compat[#compat + 1] = full
                else
                    normal[#normal + 1] = full
                end
            end
        end
    end)

    table.sort(normal)
    table.sort(compat)

    local prefer_compat = engine_version ~= "" and compare_versions(engine_version, "6.1.4") < 0
    if prefer_compat then
        return compat[1] or normal[1]
    end
    return normal[1] or compat[1]
end

local function unpack_zip_fixed()
    return run_fixed_command_list(FIXED_UNZIP_COMMANDS, 10)
end

local function extract_bundle_fixed()
    return run_fixed_command_list(FIXED_UNTAR_COMMANDS, 10)
end

local function locate_payload(out_dir)
    local feature_cfg = ""
    local app_icons = ""

    walk_tree(out_dir, 6, function(full, entry, st)
        if st.type == "reg" and entry == "feature.cfg" and feature_cfg == "" then
            feature_cfg = full
        elseif st.type == "dir" and entry == "app_icons" and app_icons == "" then
            app_icons = full
        end
    end)

    return feature_cfg, app_icons
end

local function is_safe_subpath(path, expected_root)
    local resolved = tostring(path or "")
    if resolved == "" or resolved:match("%.%.") then
        return false
    end
    return resolved:sub(1, #expected_root + 1) == (expected_root .. "/")
end

local function copy_payload(feature_cfg, app_icons)
    if not ensure_dir(FEATURE_ROOT) then
        return false
    end
    if not is_safe_subpath(feature_cfg, TMP_ROOT) then
        return false
    end
    if not copy_regular_file(feature_cfg, FEATURE_FILE) then
        return false
    end
    if path_exists(FEATURE_LINK) then
        copy_regular_file(feature_cfg, FEATURE_LINK)
    end

    if app_icons ~= "" and path_exists(app_icons) then
        if not is_safe_subpath(app_icons, TMP_ROOT) then
            return false
        end
        ensure_dir(ICON_DIR)
        local iter = fs.dir(app_icons)
        if iter then
            for entry in iter do
                if entry:match("^[A-Za-z0-9_%-]+%.png$") then
                    local src_icon = app_icons .. "/" .. entry
                    local dst_icon = ICON_DIR .. "/" .. entry
                    copy_regular_file(src_icon, dst_icon)
                end
            end
        end
    end

    return true
end

local function reload_oaf()
    return run_fixed_command_list(FIXED_RELOAD_COMMANDS, 5)
end

local function compute_status_response()
    local catalog = load_feature_catalog()
    local env = detect_oaf_environment()
    local engine_version = env.engine_version
    local plugin_version = env.plugin_version
    local data = env.raw
    local active_apps, class_stats, active_source

    if env.running then
        local apps, stats = collect_usage_overview(catalog)
        if apps and #apps > 0 then
            active_apps, class_stats = apps, stats
            active_source = "appfilter-usage"
        end
    end

    if not active_apps or #active_apps == 0 then
        local domain_source
        active_apps, class_stats, domain_source = collect_realtime_feature_overview(catalog)
        active_source = "domain-feature:" .. (domain_source or "none")
    end

    local current_version = trim(read_first_line(VERSION_FILE))
    if current_version == "" then
        current_version = catalog.version
    end
    if current_version == "" then
        current_version = DEFAULT_FEATURE_VERSION
    end

    local engine = env.installed and "OpenAppFilter" or ""
    if env.installed then
        if plugin_version ~= "" then
            engine = engine .. " " .. plugin_version
        elseif engine_version ~= "" then
            engine = engine .. " " .. engine_version
        end
    end

    return {
        success = true,
        oaf_installed = env.installed,
        oaf_running = env.running,
        degraded = not env.running,
        available = env.running or (#active_apps > 0) or (#class_stats > 0),
        status = env.running and "running" or (env.installed and "stopped" or "not-installed"),
        current_version = current_version,
        feature_format = catalog.format,
        app_count = catalog.app_count,
        engine = engine,
        engine_version = engine_version,
        enabled = tonumber(data.enable or 0) == 1,
        active_source = active_source or "none",
        active_apps = active_apps,
        class_stats = class_stats,
        last_update = os.date("%Y-%m-%d %H:%M:%S"),
    }
end

local function build_status_response()
    local fresh = read_cached_status(STATUS_CACHE_TTL)
    if fresh then
        return fresh
    end

    local lock_fd = try_acquire_lock(STATUS_LOCK_FILE)
    if not lock_fd then
        -- 单飞保护：若并发请求正在采集，立即返回最近缓存避免进程风暴
        local stale = read_cached_status(STATUS_STALE_MAX)
        if stale then
            return stale
        end
        local env = detect_oaf_environment()
        return {
            success = true,
            oaf_installed = env.installed,
            oaf_running = env.running,
            degraded = not env.running,
            available = false,
            status = env.running and "running" or (env.installed and "stopped" or "not-installed"),
            current_version = DEFAULT_FEATURE_VERSION,
            engine = env.installed and "OpenAppFilter" or "",
            engine_version = env.engine_version,
            enabled = env.running,
            active_source = "busy",
            active_apps = {},
            class_stats = {},
            last_update = os.date("%Y-%m-%d %H:%M:%S"),
        }
    end

    local ok, payload = pcall(compute_status_response)
    if ok and type(payload) == "table" then
        write_cached_status(payload)
        release_lock(lock_fd)
        return payload
    end

    release_lock(lock_fd)
    return {
        success = false,
        oaf_installed = false,
        oaf_running = false,
        degraded = true,
        available = false,
        status = "error",
        current_version = "",
        engine = "",
        active_source = "none",
        active_apps = {},
        class_stats = {},
    }
end

M.get_status_data = function()
    return build_status_response()
end

M.action_status = function()
    http.prepare_content("application/json")
    http.write(json.stringify(build_status_response()))
end

M.api_oaf_status = M.action_status

M.action_upload = function()
    if http.getenv("REQUEST_METHOD") ~= "POST" then
        http.status(405, "Method Not Allowed")
        http.prepare_content("application/json")
        http.write(json.stringify({
            success = false,
            message = "Method Not Allowed",
        }))
        return
    end

    local sec_fetch_site = trim(http.getenv("HTTP_SEC_FETCH_SITE") or ""):lower()
    if sec_fetch_site == "cross-site" then
        http.status(403, "Forbidden")
        http.prepare_content("application/json")
        http.write(json.stringify({
            success = false,
            message = "非法跨站请求。",
        }))
        return
    end

    local hdr_token = trim(http.getenv("HTTP_X_CSRF_TOKEN") or "")
    local qs_token = trim(http.getenv("QUERY_STRING") or ""):match("token=([^&]+)")
    qs_token = qs_token and util.urldecode(qs_token) or ""
    local candidate = hdr_token ~= "" and hdr_token or qs_token

    local expected = trim((d.context and d.context.authtoken) or "")
    if expected == "" then
        for _, key in ipairs({ "sysauth_https", "sysauth_http", "sysauth" }) do
            local sid = trim(http.getcookie(key) or "")
            if sid ~= "" and sid:match("^[%w_%-]+$") then
                local ok_s, sdat = pcall(util.ubus, "session", "get", { ubus_rpc_session = sid })
                if ok_s and type(sdat) == "table" and type(sdat.values) == "table" and type(sdat.values.token) == "string" then
                    expected = trim(sdat.values.token)
                    if expected ~= "" then
                        break
                    end
                end
            end
        end
    end

    local csrf_ok = false
    if expected ~= "" and #candidate == #expected and #expected >= 16 then
        local diff = 0
        for i = 1, #expected do
            diff = diff + ((candidate:byte(i) ~= expected:byte(i)) and 1 or 0)
        end
        csrf_ok = (diff == 0)
    end
    if not csrf_ok then
        http.status(403, "Forbidden")
        http.prepare_content("application/json")
        http.write(json.stringify({
            success = false,
            message = "非法请求，CSRF Token 验证失败。",
        }))
        return
    end

    local upload_lock = try_acquire_lock(UPLOAD_LOCK_FILE)
    if not upload_lock then
        http.status(429, "Too Many Requests")
        http.prepare_content("application/json")
        http.write(json.stringify({
            success = false,
            message = "已有特征库更新正在进行，请稍后重试。",
        }))
        return
    end

    local function finish_upload(payload, status_code, status_text)
        cleanup_tmp()
        fs.unlink(STATUS_CACHE_FILE)
        release_lock(upload_lock)
        if status_code then
            http.status(status_code, status_text or "")
        end
        http.prepare_content("application/json")
        http.write(json.stringify(payload))
    end

    cleanup_tmp()
    ensure_dir(TMP_ROOT)

    local original_name = ""
    local upload_received = false
    local upload_fd = nil
    local upload_size = 0
    local upload_error = nil

    http.setfilehandler(function(meta, chunk, eof)
        if upload_error then
            return
        end

        if meta and meta.name == "file" and not upload_received then
            original_name = tostring(meta.file or "feature.bin")
            upload_received = true
            upload_fd = io.open(TMP_UPLOAD_FILE, "wb")
            if not upload_fd then
                upload_error = "无法创建临时文件。"
                return
            end
        end

        if upload_fd and chunk and #chunk > 0 then
            upload_size = upload_size + #chunk
            if upload_size > MAX_SIZE then
                upload_error = "上传文件过大，请选择 32MB 以内的特征包。"
                upload_fd:close()
                upload_fd = nil
                fs.unlink(TMP_UPLOAD_FILE)
                return
            end
            upload_fd:write(chunk)
        end

        if eof and upload_fd then
            upload_fd:close()
            upload_fd = nil
        end
    end)

    http.formvalue("file")

    if upload_error then
        return finish_upload({ success = false, message = upload_error })
    end
    if not upload_received or not path_exists(TMP_UPLOAD_FILE) then
        return finish_upload({ success = false, message = "未接收到上传文件。" })
    end

    upload_size = stat_size(TMP_UPLOAD_FILE)
    if upload_size <= 0 then
        return finish_upload({ success = false, message = "上传文件为空。" })
    end
    if upload_size > MAX_SIZE then
        return finish_upload({ success = false, message = "上传文件过大，请选择 32MB 以内的特征包。" })
    end

    ensure_dir(TMP_STAGE_DIR)
    ensure_dir(TMP_PAYLOAD_DIR)

    local lower_name = original_name:lower()
    if lower_name:match("%.zip$") then
        if not unpack_zip_fixed() then
            return finish_upload({
                success = false,
                message = "zip 包解压失败，系统缺少 unzip/bsdtar 或压缩包已损坏。",
            })
        end

        local env = detect_oaf_environment()
        local candidate_path = find_archive_candidate(TMP_STAGE_DIR, env.engine_version)
        if not candidate_path or not copy_regular_file(candidate_path, TMP_BUNDLE_FILE) then
            return finish_upload({
                success = false,
                message = "zip 包里没有找到可用的 .bin 特征库文件。",
            })
        end
    else
        if not fs.rename(TMP_UPLOAD_FILE, TMP_BUNDLE_FILE) then
            if not copy_regular_file(TMP_UPLOAD_FILE, TMP_BUNDLE_FILE) then
                return finish_upload({
                    success = false,
                    message = "准备特征库文件失败。",
                })
            end
        end
    end

    if not extract_bundle_fixed() then
        return finish_upload({
            success = false,
            message = "特征库解包失败，请上传官网提供的 .bin 或 zip 包。",
        })
    end

    local feature_cfg, app_icons = locate_payload(TMP_PAYLOAD_DIR)
    if feature_cfg == "" then
        return finish_upload({
            success = false,
            message = "解包成功，但没有找到 feature.cfg。",
        })
    end

    local extracted_catalog = parse_feature_catalog(feature_cfg)
    if extracted_catalog.version == "" then
        return finish_upload({
            success = false,
            message = "特征库格式不正确，缺少版本标记。",
        })
    end

    if not copy_payload(feature_cfg, app_icons) then
        return finish_upload({
            success = false,
            message = "写入特征库失败，请检查 /etc/appfilter 是否可写。",
        })
    end

    fs.writefile(VERSION_FILE, extracted_catalog.version .. "\n")
    reload_oaf()

    return finish_upload({
        success = true,
        message = "特征库更新成功。",
        current_version = extracted_catalog.version,
        app_count = extracted_catalog.app_count,
    })
end

M.api_oaf_upload = M.action_upload

return M
