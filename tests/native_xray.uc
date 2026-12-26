let native = require("core.xray");
function check(value, message) { if (!value) die(message + "\n"); }
let config = { inbounds:[{listen:"0.0.0.0",port:443}], outbounds:[{tag:"proxy",protocol:"vless",
    settings:{vnext:[{address:"example.com",port:443,users:[{id:"00000000-0000-4000-8000-000000000001",encryption:"mlkem-test"}]}]},
    mux:{enabled:true,concurrency:128}, streamSettings:{network:"xdrive",security:"tls",
        tlsSettings:{serverName:"www.google.com",fingerprint:"hellochrome_155"},
        xdriveSettings:{service:"google-drive",secrets:["client-id","client-secret","private-test-token"],remoteFolder:"folder"},
        finalmask:{tcp:[{type:"fragment"}]},sockopt:{tcpFastOpen:true}}}],
    routing:{rules:[{type:"field",domain:["example.org"],outboundTag:"proxy"}]} };
let snapshot = sprintf("%J",config);
let outbounds = [{type:"xray",tag:"native-a",config}, {type:"xray",tag:"native-b",config}];
let profiles = native.prepare_outbounds(outbounds);
check(length(profiles)==1 && profiles[0].port==native.PORT_BASE,"identical native configs did not share an instance");
check(sprintf("%J",config)==snapshot,"native preparation mutated the source config");
check(outbounds[0].type=="socks" && outbounds[0].server=="127.0.0.1" && outbounds[0].server_port==outbounds[1].server_port,"native SOCKS bridge is invalid");
check(outbounds[0].config==null && outbounds[0].tag=="native-a","native secrets leaked into sing-box config or tag changed");
let prepared=profiles[0].config;
check(length(prepared.inbounds)==1 && prepared.inbounds[0].listen=="127.0.0.1" && prepared.inbounds[0].settings.udp,"native ingress was exposed or lost UDP");
check(prepared.outbounds[0].streamSettings.sockopt.mark==134217728 && prepared.outbounds[0].streamSettings.sockopt.tcpFastOpen,"native egress mark or original socket options lost");
let proxy=prepared.outbounds[0];
check(proxy.settings.address=="example.com" && proxy.settings.port==443 && proxy.settings.vnext==null &&
    proxy.settings.id==config.outbounds[0].settings.vnext[0].users[0].id && proxy.settings.encryption=="mlkem-test",
    "native VLESS account was not flattened");
check(proxy.mux==null && proxy.settings.multiplex.maxInnerConns==128 &&
    proxy.settings.multiplex.xudpProxyUDP443=="reject","legacy XDRIVE mux was not migrated");
check(sprintf("%J",native.prepare(prepared,native.PORT_BASE))==sprintf("%J",prepared),"non-idempotent migration");
function migrated(o) { return native.prepare({outbounds:[o]}).outbounds[0]; }
let vm=migrated({protocol:"vmess",settings:{vnext:[{address:"localhost",port:80,users:[{id:"id",security:"auto",level:1}]}]},
    mux:{enabled:true,concurrency:-1,xudpConcurrency:4,xudpProxyUDP443:"allow"}});
check(vm.settings.id=="id" && vm.settings.security=="auto" && vm.settings.level==1 &&
    vm.settings.multiplex.maxInnerConns===0 && vm.settings.multiplex.xudpMaxInnerConns==4 &&
    vm.settings.multiplex.xudpProxyUDP443=="allow","VMess or UDP-only mux changed");
for(let protocol in ["http","socks"]) {
    let c=migrated({protocol,settings:{headers:{Host:"host"},servers:[{address:"localhost",port:80,users:[{user:"test",pass:"p"}]}]}});
    check(c.settings.user=="test" && c.settings.pass=="p" && c.settings.headers.Host=="host" && c.settings.servers==null,"lost proxy account");
}
for(let protocol in ["shadowsocks","trojan"]) {
    let c=migrated({protocol,settings:{servers:[{address:"localhost",port:80,password:"p",method:"aes-128-gcm"}]}});
    check(c.settings.password=="p" && c.settings.method=="aes-128-gcm" && c.settings.port==80,"lost password or cipher");
}
let modern={address:"localhost",port:80,id:"id",multiplex:{maxInnerConns:7,maxReuseTimes:21,xudpMaxReuseTimes:22}};
check(sprintf("%J",migrated({protocol:"vless",settings:modern}).settings)==sprintf("%J",modern),"modern limits changed");
check(migrated({protocol:"vless",settings:{id:"id"},mux:{enabled:false}}).settings.multiplex==null,"disabled mux enabled");
check(migrated({protocol:"vless",settings:{id:"id"},mux:{enabled:true}}).settings.multiplex.maxInnerConns==128,"legacy default mux disabled");
let direct=migrated({protocol:"freedom",settings:{finalRules:[{action:"block",blockDelay:"10-20"}]}});
check(direct.settings.firewall[0].action=="block" && direct.settings.firewall[0].delay=="10-20" &&
    direct.settings.finalRules==null,"legacy firewall lost");
for(let invalid in [
    {protocol:"vless",settings:{vnext:[]}},
    {protocol:"socks",settings:{servers:[{},{}]}},
    {protocol:"http",settings:{servers:[{address:"a",port:1,users:[{pass:"secret"},{}]}]}},
    {protocol:"vless",settings:{address:"b",vnext:[{address:"a",port:1,users:[{id:"secret"}]}]}},
    {protocol:"vless",settings:modern,mux:{enabled:true}},
    {protocol:"vmess",settings:{},mux:{enabled:true,xudpConcurrency:-1}},
    {protocol:"vless",settings:{},mux:{enabled:true,concurrency:-1,xudpProxyUDP443:"reject"}},
    {protocol:"trojan",settings:{},mux:{enabled:true}},
    {protocol:"direct",settings:{finalRules:[],firewall:[]}}
]) {
    let failed=false;
    try { migrated(invalid); } catch(error) {
        failed=index(""+error,"outbounds[0]")>=0 && index(""+error,"secret")<0;
    }
    check(failed,"ambiguous or incompatible migration accepted or unsafe error");
}
for(let key in ["xdriveSettings","tlsSettings","finalmask"]) check(sprintf("%J",prepared.outbounds[0].streamSettings[key])==sprintf("%J",config.outbounds[0].streamSettings[key]),"native transport option lost");
check(sprintf("%J",prepared.routing)==sprintf("%J",config.routing),"native routing rules lost");
let enabled={enabled:"1",action:"connection",outbound_jsons:[sprintf("%J",{type:"xray",tag:"native",config})]};
check(native.sections_require_native([enabled]),"enabled native profile was not detected for updates");
enabled.enabled="0";
check(!native.sections_require_native([enabled]),"disabled profile selected the optional core");
enabled.enabled="1"; enabled.action="block";
check(!native.sections_require_native([enabled]),"unused native config selected the optional core");
check(native.profile_error({type:"xray",tag:"a",config:{outbounds:[]}})!="","empty native config accepted");
check(native.profile_error({type:"xray",tag:"a",config,detour:"remote"})!="","native bridge detour was silently accepted");
let many=[];
for(let i=0;i<=native.MAX_PROFILES;i++) push(many,{type:"xray",tag:"x"+i,config:{outbounds:[{protocol:"freedom",tag:"p"+i}]}});
let rejected=false;try{native.prepare_outbounds(many);}catch(error){rejected=true;}
check(rejected,"native instance limit was ignored");
print("Native Xray preservation, SOCKS bridge, update selection and limits passed\n");
let metadata = {outboundMetadata:{names:{},protocols:{},transports:{},securities:{}},servers:{}};
require("singbox.subscription").remember_outbound_metadata(metadata,"native","Native",{type:"xray",config});
check(metadata.outboundMetadata.protocols.native=="xray" && metadata.outboundMetadata.transports.native=="xdrive" && metadata.outboundMetadata.securities.native=="tls","native transport/security metadata describes the SOCKS bridge instead of the native connection");
check(index(sprintf("%J",metadata),"private-test-token")<0,"native credentials leaked into dashboard metadata");
