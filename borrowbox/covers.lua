-- Cover image cache: cache/borrowbox.koplugin/covers/<productId>.jpg

local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")

local Covers = {}

local function coverDir()
    return DataStorage:getDataDir() .. "/cache/borrowbox.koplugin/covers"
end

local function ensureDir()
    local base = DataStorage:getDataDir() .. "/cache/borrowbox.koplugin"
    for _i, dir in ipairs({ base, coverDir() }) do
        if lfs.attributes(dir, "mode") ~= "directory" then
            lfs.mkdir(dir)
        end
    end
    return lfs.attributes(coverDir(), "mode") == "directory"
end

function Covers.path(loan)
    local product = type(loan) == "table" and loan.product
    local id = type(product) == "table" and tostring(product.productId or "")
    if not id or not id:match("^[%w_%-]+$") then return nil end
    return coverDir() .. "/" .. id .. ".jpg"
end

function Covers.cached(loan)
    local path = Covers.path(loan)
    if path and lfs.attributes(path, "mode") == "file" then return path end
end

-- Download the cover if not already cached. Returns the path or nil.
function Covers.fetch(client, loan)
    local cached = Covers.cached(loan)
    if cached then return cached end
    local path = Covers.path(loan)
    local url = path and loan.product.coverUrl
    if type(url) ~= "string" or not url:match("^https://") then return nil end
    if not ensureDir() then return nil end

    local response = client:fetchExternal(url, { accept = "image/jpeg,image/*" })
    if not response or response.status_code ~= 200 or #response.body < 100 then
        return nil
    end
    local temp = path .. ".part"
    local file = io.open(temp, "wb")
    if not file then return nil end
    file:write(response.body)
    file:close()
    if not os.rename(temp, path) then
        os.remove(temp)
        return nil
    end
    return path
end

-- Delete cached covers that do not belong to any of `loans` (the current
-- loan list), so the cache does not keep growing with every past loan.
function Covers.prune(loans)
    local keep = {}
    for _i, loan in ipairs(loans or {}) do
        local p = Covers.path(loan)
        if p then keep[p] = true end
    end
    local dir = coverDir()
    if lfs.attributes(dir, "mode") ~= "directory" then return 0 end
    local removed = 0
    for name in lfs.dir(dir) do
        local p = dir .. "/" .. name
        if (name:match("%.jpg$") or name:match("%.part$")) and not keep[p]
            and lfs.attributes(p, "mode") == "file" and os.remove(p) then
            removed = removed + 1
        end
    end
    return removed
end

return Covers
