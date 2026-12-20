-- Renew and return loans, as the BorrowBox website does:
--   renew:  PUT    /api/v3/loans/<id>/_renew?currentLoanEnd=<due, seconds>
--   return: DELETE /api/v3/loans/<id>
-- (The older /api/v1/loans/<id> PUT and DELETE fail with HTTP 500 since
-- December 2026.)
-- Both return the loan (renew: the updated loan) or nil, message. A message
-- for a refusal BorrowBox explains is written for the user; anything else is
-- technical, for bug reports.

local JSON = require("json")
local Auth = require("borrowbox.auth")
local _ = require("gettext")

local LoanActions = {}

-- BorrowBox error keys (from the website) -> what to tell the user.
local REFUSALS = {
    ["err.loan.request.invalid.alreadyReturnedOrCancelled"] =
        _("This loan has already ended or been returned. Refresh your loans to update the list."),
    ["err.loan.request.invalid.ageRestriction"] =
        _("Your library does not allow this book on your card (age restriction)."),
    ["err.loan.request.invalid.notEnoughCredits"] =
        _("You have no loan credits left for this type of book, so it cannot be renewed at the moment."),
    ["err.loan.return.failed.fulfilled_by_ade"] =
        _("BorrowBox does not allow this book to be returned early because it has been downloaded with Adobe. It will be returned automatically on its due date."),
    ["err.loan.return.daily_limit_exceeded"] =
        _("You have reached your library's limit for returns today. Please try again tomorrow."),
    ["err.loan.return.weekly_limit_exceeded"] =
        _("You have reached your library's limit for returns this week. Please try again later."),
    ["err.loan.return.monthly_limit_exceeded"] =
        _("You have reached your library's limit for returns this month. Please try again later."),
}

local function decode(body)
    if type(body) ~= "string" or body == "" then return nil end
    local ok, data = pcall(JSON.decode, body)
    if ok and type(data) == "table" then return data end
end

-- The first error key BorrowBox gave, if any.
local function errorKey(data)
    local keys = type(data) == "table" and data.errorKeys
    if type(keys) == "string" then return keys end
    if type(keys) == "table" then
        for _i, key in ipairs(keys) do
            if type(key) == "string" then return key end
        end
    end
end

local function send(client, method, path, what)
    local headers, base_url_or_err = Auth.apiHeaders(client)
    if not headers then return nil, base_url_or_err end
    local base_url = base_url_or_err
    headers["origin"] = base_url
    local response, err = client:request(method, base_url .. path,
        method == "PUT" and "" or nil, headers)
    if not response then return nil, err end
    local data = decode(response.body)
    if response.status_code >= 200 and response.status_code < 300 then
        return data or {}
    end
    local key = errorKey(data)
    if key and REFUSALS[key] then
        return nil, REFUSALS[key]
    end
    return nil, what .. " returned HTTP " .. tostring(response.status_code)
        .. (key and (" (" .. key .. ")") or "")
end

local function loanPath(loan)
    if type(loan) ~= "table" or loan.id == nil then return nil end
    return "/api/v3/loans/" .. tostring(loan.id)
end

-- The plugin keeps loan dates in milliseconds; the v3 API uses seconds.
local function toMillis(value)
    if type(value) == "number" and value > 0 and value < 1e11 then
        return value * 1000
    end
    return value
end

-- Renew a loan. Returns the updated loan (endDate, renewalsLeft, ... with
-- dates in milliseconds), or {} if BorrowBox did not send it.
function LoanActions.renew(client, loan)
    local path = loanPath(loan)
    if not path or type(loan.endDate) ~= "number" then
        return nil, "Invalid loan"
    end
    local due_seconds = loan.endDate >= 1e11 and math.floor(loan.endDate / 1000) or loan.endDate
    local reply, err = send(client, "PUT",
        path .. "/_renew?currentLoanEnd=" .. string.format("%d", due_seconds),
        "BorrowBox renewal")
    if not reply then return nil, err end
    local updated = type(reply.loan) == "table" and reply.loan or reply
    local result = {}
    for key, value in pairs(updated) do result[key] = value end
    result.startDate = toMillis(result.startDate)
    result.endDate = toMillis(result.endDate)
    return result
end

-- Return a loan to the library.
function LoanActions.returnLoan(client, loan)
    local path = loanPath(loan)
    if not path then return nil, "Invalid loan" end
    return send(client, "DELETE", path, "BorrowBox return")
end

return LoanActions
