local Client = require("borrowbox.client")

local M = {}

-- Connectivity check: fetch the library login page and report only
-- non-sensitive facts (status, WAF action, content type, XSRF presence).
function M.run(base_url)
    if type(base_url) ~= "string" or base_url == "" then
        return false, "No library address"
    end
    base_url = base_url:gsub("/+$", "")

    local client = Client.new({
        base_url = base_url,
        request_timeout = 30,
        capture_tls = true,
    })

    local response, err = client:get(base_url .. "/login", { accept = "text/html" })
    if not response then
        return false, "/login transport failed: " .. tostring(err)
    end

    local waf, content_type = "none", "not provided"
    for name, value in pairs(response.headers or {}) do
        local key = type(name) == "string" and name:lower()
        if key == "x-amzn-waf-action" then waf = tostring(value)
        elseif key == "content-type" then content_type = tostring(value)
        end
    end

    local has_next_data = response.body:find("__NEXT_DATA__", 1, true) ~= nil
    local has_xsrf = client.cookies["XSRF-TOKEN"] ~= nil
    local tls = client.last_tls_info or {}

    local message = "/login HTTP " .. tostring(response.status_code)
        .. "; WAF action=" .. waf
        .. "; content-type=" .. content_type
        .. "; page data=" .. tostring(has_next_data)
        .. "; XSRF cookie=" .. tostring(has_xsrf)
        .. "; TLS=" .. tostring(tls.protocol or "unknown")
        .. " " .. tostring(tls.cipher or "")

    local ok = response.status_code == 200 and has_next_data and has_xsrf
    return ok, message
end

return M
