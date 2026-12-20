local JSON = require("json")

local Loans = {}

local function validClient(client)
    return type(client) == "table"
        and type(client.config) == "table"
        and type(client.config.base_url) == "string"
        and type(client.get) == "function"
end

local function baseUrl(client)
    return (client.config.base_url:gsub("/+$", ""))
end

-- Extract the Next.js page state (`__NEXT_DATA__`) from a BorrowBox page.
function Loans.parseNextData(html)
    if type(html) ~= "string" then
        return nil, "Page did not contain a readable body"
    end

    local _, tag_end = html:find(
        "<script[^>]-id%s*=%s*['\"]__NEXT_DATA__['\"][^>]*>"
    )
    if not tag_end then
        return nil, "Could not find Next.js page data"
    end

    local closing_start = html:find("</script%s*>", tag_end + 1)
    if not closing_start then
        return nil, "Next.js page data script was not closed"
    end

    local decoded, data = pcall(JSON.decode, html:sub(tag_end + 1, closing_start - 1))
    if not decoded or type(data) ~= "table" then
        return nil, "Could not decode Next.js page data"
    end
    return data
end

local function fetchPage(client, path, what)
    local response, request_error = client:get(baseUrl(client) .. path, {
        ["accept"] = "text/html,application/xhtml+xml",
    })
    if not response then
        return nil, request_error or ("Could not retrieve " .. what)
    end
    if response.status_code ~= 200 then
        return nil, what .. " returned HTTP " .. tostring(response.status_code)
    end
    return Loans.parseNextData(response.body)
end

-- BorrowBox dates are milliseconds in the loan records the plugin keeps, but
-- seconds in the newer loan lists.
local function toMillis(value)
    if type(value) ~= "number" then return value end
    if value > 0 and value < 1e11 then return value * 1000 end
    return value
end

-- Convert an item from the newer loan list ({ loan = {...}, product = {...} })
-- into the loan record the rest of the plugin uses (as /api/v1/loans/<id>
-- returns it): id, startDate/endDate in ms, renewalsLeft, product, ...
local function fromBucketItem(item)
    local info, product = item.loan, item.product
    if type(info) ~= "table" or info.loanId == nil or type(product) ~= "table" then
        return nil
    end
    local copy = {}
    for key, value in pairs(product) do copy[key] = value end
    if type(product.series) == "table" then
        copy.seriesName = copy.seriesName or product.series.name
        copy.seriesNumber = copy.seriesNumber or product.series.number
    end
    return {
        id = tostring(info.loanId),
        loanType = info.loanType,
        startDate = toMillis(info.startDate),
        endDate = toMillis(info.endDate),
        renewalsLeft = info.renewalsLeft,
        productExpired = info.productExpired,
        product = copy,
    }
end

local function isLoanBuckets(query)
    local key = query.queryKey
    local data = query.state and query.state.data
    if type(key) ~= "table" or type(data) ~= "table" or type(data.slots) ~= "table" then
        return false
    end
    for _i, part in ipairs(key) do
        if type(part) == "string" and part:find("/loans/buckets", 1, true)
            and not part:find("history", 1, true) then
            return true
        end
    end
    return false
end

-- The full loan record (summary, ISBN, file format, ...), which the newer
-- loan list leaves out. Returns nil if it cannot be fetched.
local function fullRecord(client, id)
    local ok_auth, Auth = pcall(require, "borrowbox.auth")
    if not ok_auth then return nil end
    local headers, base_url = Auth.apiHeaders(client)
    if not headers then return nil end
    local response = client:get(base_url .. "/api/v1/loans/" .. id, headers)
    if not response or response.status_code ~= 200 then return nil end
    local ok, record = pcall(JSON.decode, response.body or "")
    if ok and type(record) == "table" and tostring(record.id) == id
        and type(record.product) == "table" then
        return record
    end
end

function Loans.getActiveLoans(client)
    if not validClient(client) then
        return nil, "Invalid BorrowBox client"
    end

    local data, err = fetchPage(client, "/home/my-loans", "My Loans page")
    if not data then return nil, err end

    local page_props = data.props and data.props.pageProps
    local dehydrated = page_props and page_props.dehydratedState
    local queries = dehydrated and dehydrated.queries

    if type(queries) ~= "table" then
        return nil, "Could not find loan queries in My Loans page data"
    end

    for _i, query in ipairs(queries) do
        local query_key = query.queryKey
        -- Original My Loans page (until December 2026).
        if type(query_key) == "table" and query_key[1] == "activeLoansAndReserves" then
            local query_data = query.state and query.state.data
            local loans = query_data and query_data.loans
            if type(loans) ~= "table" then
                return nil, "Unexpected active loans data format"
            end
            return loans
        end
        -- Current page: loans grouped by format ("slots"), dates in seconds.
        if isLoanBuckets(query) then
            local loans = {}
            for _j, slot in ipairs(query.state.data.slots) do
                for _k, item in ipairs(type(slot) == "table" and slot.items or {}) do
                    local loan = type(item) == "table" and fromBucketItem(item)
                    if loan then
                        local record = fullRecord(client, loan.id)
                        if record then
                            -- Keep the list's dates if the record has none.
                            record.endDate = record.endDate or loan.endDate
                            record.startDate = record.startDate or loan.startDate
                            loan = record
                        end
                        loans[#loans + 1] = loan
                    end
                end
            end
            return loans
        end
    end

    return nil, "Could not find active loans in the My Loans page"
end

-- Plain-text description helpers for menus.
function Loans.title(loan)
    local product = type(loan) == "table" and loan.product
    local title = type(product) == "table" and product.title
    if type(title) ~= "string" or title == "" then
        return "Untitled loan"
    end
    return title
end

function Loans.authors(loan)
    local product = type(loan) == "table" and loan.product
    local names = {}
    if type(product) == "table" and type(product.authors) == "table" then
        for _, author in ipairs(product.authors) do
            if type(author) == "table" and type(author.name) == "string" then
                names[#names + 1] = author.name
            end
        end
    end
    return table.concat(names, ", ")
end

-- Only Adobe-protected (ACSM) eBooks can be fulfilled on-device.
function Loans.isDownloadable(loan)
    local product = type(loan) == "table" and loan.product
    if type(product) ~= "table" or loan.id == nil then
        return false, "Missing loan details"
    end
    local format = type(product.format) == "string" and product.format:lower() or ""
    if format == "" and product.loanFormat ~= nil then
        -- Newer loan list: "eBooks", "eAudiobooks", ... and no file format.
        if product.loanFormat ~= "eBooks" then
            return false, "Not an eBook (" .. tostring(product.loanFormat) .. ")"
        end
    elseif format ~= "epub" and format ~= "pdf" then
        return false, "Not an eBook (" .. tostring(product.format) .. ")"
    end
    if product.downloadProtection ~= nil and product.downloadProtection ~= "encryptedAcs" then
        return false, "Unsupported protection: " .. tostring(product.downloadProtection)
    end
    return true
end

-- Read the loan access page and return the ACSM URL.
function Loans.getDownloadInfo(client, loan_id)
    if not validClient(client) then
        return nil, "Invalid BorrowBox client"
    end
    local id = tostring(loan_id or "")
    if not id:match("^[%w_%-]+$") then
        return nil, "Invalid loan ID"
    end

    local data, err = fetchPage(client, "/home/my-loans/access/" .. id, "Loan access page")
    if not data then return nil, err end

    local page_props = data.props and data.props.pageProps
    local access_info = type(page_props) == "table" and page_props.accessInfo
    if type(access_info) ~= "table" then
        return nil, "Loan access information is unavailable. The loan may have been returned."
    end

    local info = access_info.downloadInfo
    if type(info) ~= "table" then
        return nil, "No download information is available for this loan"
    end
    if info.type ~= "EBookDownloadLink" then
        return nil, "Unsupported download type: " .. tostring(info.type)
    end
    if type(info.acsUrl) ~= "string" or not info.acsUrl:match("^https://") then
        return nil, "No ACSM download URL found"
    end

    return {
        acs_url = info.acsUrl,
        product_id = info.productId,
    }
end

-- Fetch the ACSM document and write it to `output_path`.
function Loans.downloadAcsm(client, acs_url, output_path)
    local response, err = client:fetchExternal(acs_url, {
        ["accept"] = "application/vnd.adobe.adept+xml, */*",
    })
    if not response then
        return nil, err or "ACSM download failed"
    end
    if response.status_code ~= 200 then
        return nil, "ACSM download returned HTTP " .. tostring(response.status_code)
    end
    local body = response.body
    if type(body) ~= "string" or not body:sub(1, 4096):find("<fulfillmentToken", 1, true) then
        return nil, "Download did not return a valid ACSM file"
    end

    local temp_path = output_path .. ".part"
    local file, open_err = io.open(temp_path, "wb")
    if not file then
        return nil, "Could not write ACSM file: " .. tostring(open_err)
    end
    local written = file:write(body)
    file:close()
    if not written or not os.rename(temp_path, output_path) then
        os.remove(temp_path)
        return nil, "Could not save ACSM file"
    end
    return output_path
end

return Loans
