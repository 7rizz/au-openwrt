module("luci.controller.UAmask", package.seeall)

function index()
    entry({"admin", "services", "UAmask"}, cbi("UAmask"), "UA-mask 防检测", 55)
end