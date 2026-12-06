-- Loan download pipeline: loan -> ACSM -> Adobe fulfilment -> EPUB/PDF.
--
-- These functions do blocking network and file work and contain no UI, so
-- they can run inside a KOReader subprocess and be tested headless.

local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local Loans = require("borrowbox.loans")
local storage = require("borrowbox.storage")
local naming = require("borrowbox.adobe.util.naming")
local xml = require("borrowbox.adobe.util.xml")

local Downloads = {}

local function exists(path)
    return type(path) == "string" and lfs.attributes(path, "mode") == "file"
end

local function joinPath(dir, name)
    return (dir:gsub("/+$", "")) .. "/" .. name
end

-- Fulfilled-book index: { ["loan:<id>"] = path, ["<resourceId>"] = path }.
local function indexPath()
    return storage.getDataDirectory() .. "/fulfilled.json"
end

function Downloads.loadIndex()
    local file = io.open(indexPath(), "rb")
    if not file then return {} end
    local contents = file:read("*a")
    file:close()
    local ok, data = pcall(json.decode, contents or "")
    if ok and type(data) == "table" then return data end
    return {}
end

local function saveIndex(index)
    -- Drop entries whose book no longer exists.
    for key, path in pairs(index) do
        if not exists(path) then index[key] = nil end
    end
    local ok_dir = storage.ensureDataDirectory()
    if not ok_dir then return false end
    local ok, encoded = pcall(json.encode, index)
    if not ok then return false end
    return storage.writeFile(indexPath(), encoded .. "\n")
end

-- Path of an existing fulfilled book for this loan, if any.
function Downloads.findExisting(loan_id)
    local path = Downloads.loadIndex()["loan:" .. tostring(loan_id)]
    if exists(path) then return path end
end

local function firstValue(value)
    if type(value) == "table" then return value[1] end
    return value
end

-- Read title, resource ID and format from an ACSM file.
function Downloads.parseAcsm(acsm_path)
    local file = io.open(acsm_path, "rb")
    if not file then return nil end
    local contents = file:read("*a")
    file:close()
    local ok, parsed = pcall(xml.deserialize, contents)
    local token = ok and type(parsed) == "table" and parsed.fulfillmentToken
    local info = type(token) == "table" and token.resourceItemInfo
    if type(info) ~= "table" then return nil end
    local meta = type(info.metadata) == "table" and info.metadata or {}
    local item = type(info.resourceItem) == "table" and info.resourceItem or {}
    return {
        title = firstValue(meta["dc:title"]),
        creator = firstValue(meta["dc:creator"]),
        format = firstValue(meta["dc:format"]) or firstValue(type(item.asset) == "table" and item.asset.assetType),
        resource_id = firstValue(info.resource),
    }
end

-- Turn Adobe fulfilment error codes into an explanation for the user.
local ADOBE_ERRORS = {
    E_LIC_ALREADY_FULFILLED_BY_ANOTHER_USER =
        "This loan was already downloaded with a different Adobe activation "
        .. "(for example in Adobe Digital Editions, another app, or on another "
        .. "device). Adobe only lets the activation that downloaded a loan first "
        .. "download it again. If you have a backup of this device's earlier "
        .. "activation, restore it under Advanced.",
    E_LIC_LOAN_EXPIRED = "This loan has expired.",
    E_ADEPT_REQUEST_EXPIRED = "The download link has expired. Please try again.",
}

function Downloads.explainError(err)
    if type(err) ~= "string" then return err end
    for code, text in pairs(ADOBE_ERRORS) do
        if err:find(code, 1, true) then
            return text .. "\n(" .. code .. ")"
        end
    end
    return err
end

-- Reserve a unique path by atomically creating an empty placeholder file.
local function reserveUniquePath(dir, base, ext)
    local candidate = joinPath(dir, base .. ext)
    for i = 0, 999 do
        if i > 0 then candidate = joinPath(dir, base .. " (" .. i .. ")" .. ext) end
        local file = io.open(candidate, "wx")
        if file then
            file:close()
            return candidate
        end
    end
    return nil, "Could not find a free file name in " .. dir
end

-- Step 1: fetch the loan's ACSM into download_dir. Returns the ACSM path.
function Downloads.downloadAcsm(client, loan, download_dir)
    local ok, why = Loans.isDownloadable(loan)
    if not ok then return nil, why end

    local info, err = Loans.getDownloadInfo(client, loan.id)
    if not info then return nil, err end

    local base = naming.sanitizeTitle(Loans.title(loan)) or ("borrowbox-" .. tostring(loan.id))
    local acsm_path = joinPath(download_dir, base .. ".acsm")
    return Loans.downloadAcsm(client, info.acs_url, acsm_path)
end

-- Step 2: fulfil an ACSM with the given activation into books_dir.
-- options: { loan_id, delete_acsm, replace_path }
-- Returns { output_path, acsm_deleted } or nil, error.
function Downloads.fulfil(acsm_path, books_dir, activation, options)
    options = options or {}
    local fulfillment = require("borrowbox.adobe.fulfillment")

    local meta = Downloads.parseAcsm(acsm_path) or {}
    local ext = meta.format == "application/pdf" and ".pdf" or ".epub"
    local base = naming.sanitizeTitle(meta.title)
        or acsm_path:match("([^/]+)%.[Aa][Cc][Ss][Mm]$")
        or "borrowbox-book"

    local output_path, reserve_err = reserveUniquePath(books_dir, base, ext)
    if not output_path then return nil, reserve_err end

    local result, err = fulfillment.process(
        acsm_path, output_path,
        activation.creds, activation.deviceUUID, activation.fingerprint, activation.authCert
    )
    if not result then
        -- Remove the empty placeholder; keep the ACSM for a retry.
        local attr = lfs.attributes(output_path)
        if attr and attr.size == 0 then os.remove(output_path) end
        require("logger").warn("[BorrowBox] Adobe fulfilment failed:", tostring(err))
        return nil, Downloads.explainError(err)
    end

    local final_path = result.outputPath

    -- "Download again": replace the previous copy in place so KOReader keeps
    -- its reading progress, which is tied to the file path.
    local replace = options.replace_path
    if replace and replace ~= final_path and exists(replace) and exists(final_path) then
        if os.rename(final_path, replace) then
            final_path = replace
        end
    end

    local index = Downloads.loadIndex()
    if options.loan_id then index["loan:" .. tostring(options.loan_id)] = final_path end
    if meta.resource_id then index[meta.resource_id] = final_path end
    saveIndex(index)

    -- Only delete the ACSM after the book has been written successfully.
    local acsm_deleted = false
    if options.delete_acsm and exists(final_path) then
        acsm_deleted = os.remove(acsm_path) ~= nil
    end

    return {
        output_path = final_path,
        acsm_deleted = acsm_deleted,
    }
end

return Downloads
