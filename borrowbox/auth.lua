local JSON = require("json")

local M = {}

local APP_NAME = "ppui"

local function parseSiteConfig(html)
    if type(html) ~= "string" then
        return nil, nil, "BorrowBox login page did not contain readable HTML"
    end

    local script = html:match(
        "<script[^>]-id%s*=%s*[\"']__NEXT_DATA__[\"'][^>]*>(.-)</script>"
    )

    if not script then
        return nil, nil, "Could not find Next.js application data on the login page"
    end

    local decoded, data = pcall(JSON.decode, script)
    if not decoded or type(data) ~= "table" then
        return nil, nil, "Could not decode BorrowBox login page configuration"
    end

    local props = data.props
    local site_context = type(props) == "table" and props.siteContext or nil

    if type(site_context) ~= "table" then
        return nil, nil, "Could not find library siteContext on the BorrowBox login page"
    end

    local site_id = site_context.siteId
    local locale = site_context.locale

    if type(site_id) ~= "string" or not site_id:match("%S") then
        return nil, nil, "BorrowBox siteContext has no valid siteId"
    end

    if type(locale) ~= "string" or not locale:match("%S") then
        return nil, nil, "BorrowBox siteContext has no valid locale"
    end

    return site_id, locale
end

local function validSiteConfig(config)
    return type(config) == "table"
        and type(config.site_id) == "string"
        and config.site_id:match("%S") ~= nil
        and type(config.locale) == "string"
        and config.locale:match("%S") ~= nil
end

function M.authenticate(client, username, password)
    if type(client) ~= "table" or type(client.config) ~= "table" or
        type(client.config.base_url) ~= "string" or
        type(client.get) ~= "function" or
        type(client.post) ~= "function" or
        type(client.cookies) ~= "table" then
        return false, "Invalid BorrowBox client"
    end

    if type(username) ~= "string" or username == "" or
        type(password) ~= "string" or password == "" then
        return false, "Username and password are required"
    end

    local base_url = client.config.base_url:gsub("/+$", "")

    local response, err = client:get(base_url .. "/login")

    if not response then
        return false, err or "Could not fetch BorrowBox login page"
    end

    if response.status_code < 200 or response.status_code >= 300 then
        return false, "Login page returned HTTP " .. tostring(response.status_code)
    end

    local site_id, locale, config_error = parseSiteConfig(response.body)
    if not site_id then
        return false, config_error
    end

    local xsrf_token = client.cookies["XSRF-TOKEN"]
    if not xsrf_token then
        local header_names = {}
        for name in pairs(response.headers or {}) do
            header_names[#header_names + 1] = name
        end
        table.sort(header_names)

        local cookie_names = {}
        for name in pairs(client.cookies or {}) do
            cookie_names[#cookie_names + 1] = name
        end
        table.sort(cookie_names)

        return false,
            "XSRF diagnostic: Set-Cookie header="
            .. tostring((response.headers or {})["set-cookie"] ~= nil)
            .. "; headers=[" .. table.concat(header_names, ", ") .. "]"
            .. "; cookies=[" .. table.concat(cookie_names, ", ") .. "]"
    end

    local encoded, body = pcall(JSON.encode, {
        username = username,
        password = password,
    })

    if not encoded or type(body) ~= "string" then
        return false, "Could not encode BorrowBox login request"
    end

    local headers = {
        ["accept"] = "application/json",
        ["content-type"] = "application/json",
        ["app-name"] = APP_NAME,
        ["app-siteId"] = site_id,
        ["app-language"] = locale,
        ["x-xsrf-token"] = xsrf_token,
        ["origin"] = base_url,
    }

    response, err = client:post(
        base_url .. "/api/v1/auth/login",
        body,
        headers
    )

    if not response then
        return false, err or "BorrowBox login request failed"
    end

    if response.status_code ~= 200 then
        return false, "BorrowBox login returned HTTP " .. tostring(response.status_code)
    end

    xsrf_token = client.cookies["XSRF-TOKEN"]
    if not xsrf_token then
        return false, "BorrowBox did not retain an XSRF token after login"
    end

    response, err = client:get(
        base_url .. "/api/v1/credits",
        {
            ["accept"] = "application/json",
            ["app-name"] = APP_NAME,
            ["app-siteId"] = site_id,
            ["app-language"] = locale,
            ["x-xsrf-token"] = xsrf_token,
        }
    )

    if not response then
        return false, err or "BorrowBox session verification failed"
    end

    if response.status_code ~= 200 then
        return false, "BorrowBox session verification returned HTTP " .. tostring(response.status_code)
    end

    client.site_config = {
        site_id = site_id,
        locale = locale,
    }

    return true
end

-- Headers for BorrowBox API calls made with a signed-in client, as the
-- library website sends them. Returns headers, base URL or nil, error.
function M.apiHeaders(client)
    if type(client) ~= "table" or type(client.config) ~= "table" or
        type(client.config.base_url) ~= "string" or
        type(client.get) ~= "function" or
        type(client.cookies) ~= "table" then
        return nil, "Invalid BorrowBox client"
    end

    if not validSiteConfig(client.site_config) then
        return nil, "BorrowBox session has no valid library site configuration"
    end

    local xsrf_token = client.cookies["XSRF-TOKEN"]
    if type(xsrf_token) ~= "string" or xsrf_token == "" then
        return nil, "BorrowBox session has no XSRF token"
    end

    local base_url = client.config.base_url:gsub("/+$", "")
    return {
        ["accept"] = "application/json",
        ["app-name"] = APP_NAME,
        ["app-siteId"] = client.site_config.site_id,
        ["app-language"] = client.site_config.locale,
        ["x-xsrf-token"] = xsrf_token,
    }, base_url
end

function M.verifySession(client)
    local headers, base_url_or_err = M.apiHeaders(client)
    if not headers then
        return false, base_url_or_err
    end
    local base_url = base_url_or_err

    local response, err = client:get(base_url .. "/api/v1/credits", headers)

    if not response then
        return false, err or "BorrowBox session check failed"
    end

    if response.status_code ~= 200 then
        local waf_action
        for name, value in pairs(response.headers or {}) do
            if string.lower(name) == "x-amzn-waf-action" then
                waf_action = value
                break
            end
        end

        local message = "BorrowBox session check returned HTTP "
            .. tostring(response.status_code)

        if type(waf_action) == "string" and waf_action ~= "" then
            message = message .. " (AWS WAF action: " .. waf_action .. ")"
        end

        return false, message
    end

    return true, nil, client.cookies
end

return M
