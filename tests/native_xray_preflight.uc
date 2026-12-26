// Exercise the real version gate, candidate filename and Xray run -test.
let fs = require("fs");
let native = require("core.xray");
let runtime = require("singbox.xray");
let id = "00000000-0000-4000-8000-000000000001";
let outbounds = [
    {protocol:"vless",settings:{vnext:[{address:"127.0.0.1",port:443,users:[{id,encryption:"none"}]}]},
        mux:{enabled:true,concurrency:8,xudpConcurrency:4}},
    {protocol:"vmess",settings:{vnext:[{address:"127.0.0.1",port:443,users:[{id,security:"auto"}]}]}},
    {protocol:"socks",settings:{servers:[{address:"127.0.0.1",port:1080,users:[{user:"test",pass:"p"}]}]}},
    {protocol:"http",settings:{servers:[{address:"127.0.0.1",port:8080,users:[{user:"test",pass:"p"}]}]}},
    {protocol:"trojan",settings:{servers:[{address:"127.0.0.1",port:443,password:"test"}]}},
    {protocol:"shadowsocks",settings:{servers:[{address:"127.0.0.1",port:443,method:"aes-128-gcm",password:"test"}]}},
    {protocol:"freedom",settings:{finalRules:[{action:"allow",ip:["127.0.0.1"]}]}}
];
let manifest = ARGV[0];
function preflight() {
    let data = sprintf("%J", [{port:native.PORT_BASE,config:{outbounds}}]);
    if (fs.writefile(manifest, data) == null) die("Cannot write test manifest\n");
    let ok = runtime.check_profiles(manifest);
    if (fs.readfile(manifest) != data) die("Preflight changed input\n");
    return ok;
}
if (!preflight()) die("Legacy profile migration failed Xray validation\n");
outbounds[0].settings.vnext[0].users[0].id = "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx";
if (preflight()) die("Xray validation accepted invalid ID\n");
print("Real Xray migration and rejection checks passed\n");
