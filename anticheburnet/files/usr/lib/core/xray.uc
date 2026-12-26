#!/usr/bin/ucode
// Translate legacy Xray JSON only on the working copy. Keep UCI suitable for rollback.
let common = require("core.common");
let constants = require("singbox.constants");
const PORT_BASE = 10840;
const MAX_PROFILES = 8;
const VERSION = "26.12.22";

// Shared by subscription conversion and both native entry points. Never pick
// the first account or endpoint from an ambiguous legacy configuration.
function flat_settings(protocol, settings) {
    let vnext = protocol == "vless" || protocol == "vmess";
    let auth = protocol == "http" || protocol == "socks";
    if (!vnext && !auth && protocol != "shadowsocks" && protocol != "trojan") return settings;
    if (type(settings) != "object") die("missing settings");
    let field = vnext ? "vnext" : "servers";
    if (index(keys(settings), vnext ? "servers" : "vnext") >= 0 || index(keys(settings), "users") >= 0)
        die("unexpected nested settings");
    if (index(keys(settings), field) < 0) return settings;
    let list = settings[field];
    if (type(list) != "array" || length(list) != 1 || type(list[0]) != "object")
        die(field + " must contain exactly one endpoint");
    let server = list[0], users = server.users;
    if (server.address == null || server.port == null) die(field + " requires address and port");
    if (vnext && (type(users) != "array" || length(users) != 1))
        die(field + "[0].users requires exactly one account");
    if (users != null && (type(users) != "array" || length(users) > 1 ||
        (length(users) && ((!vnext && !auth) || type(users[0]) != "object"))))
        die(field + "[0].users has invalid or ambiguous accounts");
    let result = {};
    for (let key, value in settings) {
        if (key == field) continue;
        if (index(["address","port","id","flow","encryption","security","method","password","user","pass","email","level"], key) >= 0)
            die("mixed flat and nested " + field + " settings");
        result[key] = value;
    }
    for (let key, value in server) {
        if (key == "users") continue;
        if (index(keys(result), key) >= 0 || key == "vnext" || key == "servers")
            die("conflicting " + field + " fields");
        result[key] = value;
    }
    if (type(users) == "array" && length(users)) {
        for (let key, value in users[0]) {
            if (index(keys(result), key) >= 0 || index(["users","servers","vnext"], key) >= 0)
                die("conflicting " + field + "[0].users fields");
            result[key] = value;
        }
        if (auth && result.password != null) {
            if (result.pass != null && result.pass != result.password) die("conflicting account passwords");
            result.pass = result.password;
            delete result.password;
        }
    }
    return result;
}

function migrate_mux(outbound, protocol) {
    let mux = outbound.mux;
    delete outbound.mux;
    if (mux == null) return;
    if (type(mux) != "object" || (mux.enabled != null && type(mux.enabled) != "bool"))
        die("invalid mux.enabled");
    if (!mux.enabled) return;
    if (protocol != "vless" && protocol != "vmess") die("mux requires VLESS or VMess");
    let settings = outbound.settings;
    if (settings.multiplex != null) die("conflicting mux and settings.multiplex");
    let tcp = mux.concurrency ?? 0, udp = mux.xudpConcurrency ?? 0;
    if (type(tcp) != "int" || type(udp) != "int" || tcp < -32768 || udp < -32768 || tcp > 32767 || udp > 32767)
        die("invalid mux concurrency");
    let policy = mux.xudpProxyUDP443 || "reject";
    if (index(["reject","allow","skip"], policy) < 0) die("invalid mux.xudpProxyUDP443");
    // 26.11.9 raised 0..128 to 128. In 26.12.22 zero disables the
    // TCP pool, and UDP falls back to TCP when its own pool is absent.
    if (udp < 0 && tcp >= 0) die("negative mux.xudpConcurrency cannot bypass an active TCP pool");
    if (tcp < 0 && udp <= 0) {
        // The legacy handler still filtered port 443 before checking the
        // disabled pools. The new core removes Multiplex entirely in this case.
        if (policy == "reject") die("mux cannot reject UDP/443 with both pools disabled");
        return;
    }
    settings.multiplex = {
        maxInnerConns: tcp < 0 ? 0 : (tcp < 128 ? 128 : tcp),
        xudpMaxInnerConns: udp, xudpProxyUDP443: policy
    };
}

function migrate_outbound(outbound) {
    let protocol = lc(outbound.protocol);
    if (protocol == "freedom" || protocol == "direct") {
        let settings = outbound.settings;
        if (type(settings) == "object" && settings.finalRules != null) {
            if (settings.firewall != null) die("conflicting finalRules and firewall");
            settings.firewall = settings.finalRules;
            delete settings.finalRules;
        }
        if (type(settings) == "object" && type(settings.firewall) == "array") {
            for (let rule in settings.firewall) {
                if (type(rule) != "object" || rule.blockDelay == null) continue;
                if (rule.delay != null && rule.delay != rule.blockDelay) die("conflicting firewall delays");
                rule.delay = rule.blockDelay;
                delete rule.blockDelay;
            }
        }
    } else if (index(["vless","vmess","http","socks","trojan","shadowsocks"], protocol) >= 0) {
        outbound.settings = flat_settings(protocol, outbound.settings);
    }
    migrate_mux(outbound, protocol);
}

function config_error(config) {
    if (type(config) != "object" || type(config.outbounds) != "array" || !length(config.outbounds))
        return "Native Xray config must contain a non-empty outbounds array";
    if (length(sprintf("%J", config)) > 1048576) return "Native Xray config exceeds 1 MB";
    for (let outbound in config.outbounds)
        if (type(outbound) != "object" || type(outbound.protocol) != "string" || outbound.protocol == "")
            return "Invalid native Xray outbound";
    return "";
}

function prepare(config, port) {
    let error = config_error(config);
    if (error != "") die(error + "\n");
    if (port == null) port = 10810;
    if (type(port) != "int" || port < 1 || port > 65535) die("Invalid native Xray SOCKS port\n");
    config = json(sprintf("%J", config));
    config.inbounds = [{ tag: "anticheburnet-socks", listen: "127.0.0.1", port,
        protocol: "socks", settings: { auth: "noauth", udp: true } }];
    for (let i = 0; i < length(config.outbounds); i++) {
        let outbound = config.outbounds[i];
        try { migrate_outbound(outbound); }
        catch (error) { die("Native Xray outbounds[" + i + "]: " + error + "\n"); }
        if (type(outbound.streamSettings) != "object") outbound.streamSettings = {};
        if (type(outbound.streamSettings.sockopt) != "object") outbound.streamSettings.sockopt = {};
        outbound.streamSettings.sockopt.mark = constants.OUTBOUND_MARK;
    }
    return config;
}

function profile_error(outbound) {
    if (type(outbound) != "object" || outbound.type != "xray") return "Invalid native Xray profile";
    if (type(outbound.tag) != "string" || trim(outbound.tag) == "") return "Native Xray profile needs a tag";
    for (let key in keys(outbound))
        if (key != "type" && key != "tag" && key != "config")
            return "Native Xray profile accepts only type, tag and config; put Xray settings inside config";
    return config_error(outbound.config);
}

function prepare_outbounds(outbounds) {
    let profiles = [], seen = {};
    for (let outbound in outbounds) {
        if (outbound.type != "xray") continue;
        let error = profile_error(outbound);
        if (error != "") die(error + "\n");
        let serialized = sprintf("%J", outbound.config);
        let port = seen[serialized];
        if (port == null) {
            if (length(profiles) >= MAX_PROFILES) die("At most 8 distinct native Xray profiles are supported\n");
            port = PORT_BASE + length(profiles);
            seen[serialized] = port;
            push(profiles, { port, config: prepare(outbound.config, port) });
        }
        delete outbound.config;
        outbound.type = "socks";
        outbound.server = "127.0.0.1";
        outbound.server_port = port;
        outbound.version = "5";
    }
    return profiles;
}

function configured_outbounds(sections) {
    let result = [];
    for (let section in sections) {
        if (!common.bool_option(section, "enabled", true) ||
            index([ "connection", "proxy", "outbound", "vpn" ], common.option(section, "action", "")) < 0) continue;
        let items = section.outbound_jsons || section.outbound_json || [];
        if (type(items) != "array") items = [ items ];
        for (let item in items) {
            let value;
            try { value = json(item); } catch (error) { continue; }
            if (type(value) == "object" && value.type == "xray") push(result, value);
        }
    }
    return result;
}
function sections_require_native(sections) {
    return length(configured_outbounds(sections)) > 0;
}

function standalone_enabled() {
    let uci = require("core.uci");
    return common.bool_option(uci.get_all("anticheburnet_xray", "settings"), "enabled", false);
}

function required() {
    let uci = require("core.uci");
    return sections_require_native(uci.section_objects("anticheburnet", "section")) || standalone_enabled();
}

// This structural preflight runs while the previous binary may still be
// installed. Only the matching new binary can run the final config test.
function check_migration() {
    let uci = require("core.uci");
    prepare_outbounds(configured_outbounds(uci.section_objects("anticheburnet", "section")));
    if (standalone_enabled()) prepare(common.read_json_file("/etc/anticheburnet/xray/config.json"));
    return true;
}

return { VERSION, PORT_BASE, MAX_PROFILES, flat_settings, config_error, profile_error, prepare, prepare_outbounds,
    configured_outbounds, sections_require_native, standalone_enabled, check_migration, required };
