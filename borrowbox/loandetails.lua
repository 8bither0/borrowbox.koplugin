-- Loan details dialog: cover, metadata, summary and action buttons.

local Blitbuffer = require("ffi/blitbuffer")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local MovableContainer = require("ui/widget/container/movablecontainer")
local ScrollTextWidget = require("ui/widget/scrolltextwidget")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Screen = Device.screen
local _ = require("gettext")

local LoanDetails = InputContainer:extend{
    loan = nil,          -- BorrowBox loan record
    cover_path = nil,    -- cached cover image, optional
    on_device = nil,     -- path of the downloaded book, optional
    show_due = false,    -- show due date and renewals (tied to delete-on-expiry)
    buttons = nil,       -- rows of { text, callback, enabled } (dialog closes first)
}

local function formatDate(ms)
    if type(ms) ~= "number" then return nil end
    return os.date("%d %b %Y", math.floor(ms / 1000))
end

local function formatSize(bytes)
    if type(bytes) ~= "number" then return nil end
    return string.format("%.1f MB", bytes / 1048576)
end

local function stripHtml(text)
    if type(text) ~= "string" then return nil end
    text = text:gsub("<br%s*/?>", "\n"):gsub("</p>", "\n\n"):gsub("<[^>]+>", "")
    text = text:gsub("&amp;", "&"):gsub("&quot;", "\""):gsub("&#39;", "'")
        :gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&nbsp;", " ")
    return (text:gsub("\n\n\n+", "\n\n"):match("^%s*(.-)%s*$"))
end

local function names(list)
    local result = {}
    if type(list) == "table" then
        for _i, item in ipairs(list) do
            if type(item) == "table" and type(item.name) == "string" then
                result[#result + 1] = item.name
            end
        end
    end
    return table.concat(result, ", ")
end

function LoanDetails:metadataText()
    local loan, product = self.loan, self.loan.product or {}
    local lines = {}
    local function add(label, value)
        if value ~= nil and value ~= "" then
            lines[#lines + 1] = label and (label .. ": " .. tostring(value)) or tostring(value)
        end
    end

    add(nil, product.title)
    add(nil, names(product.authors))
    if type(product.seriesName) == "string" and product.seriesName ~= "" then
        add(_("Series"), product.seriesName
            .. (product.seriesNumber and (" #" .. tostring(product.seriesNumber)) or ""))
    end
    lines[#lines + 1] = ""
    if self.show_due then
        add(_("Due"), formatDate(loan.endDate))
        if type(loan.renewalsLeft) == "number" then
            add(_("Renewals left"), loan.renewalsLeft)
        end
    end
    add(_("Status"), self.on_device and _("Downloaded to this device") or _("Not downloaded"))
    lines[#lines + 1] = ""
    add(_("Genre"), names(product.genres))
    add(_("Publisher"), product.publisher)
    add(_("Published"), formatDate(product.releaseDate))
    local specifics = type(product.formatSpecifics) == "table" and product.formatSpecifics or {}
    add(_("Pages"), specifics.numberOfPages)
    add(_("Format"), product.format and (product.format .. (specifics.fileSize and (", " .. formatSize(specifics.fileSize)) or "")))
    add(_("ISBN"), product.isbn)
    return (table.concat(lines, "\n"):gsub("\n\n+$", ""))
end

function LoanDetails:init()
    if Device:isTouchDevice() then
        self.ges_events.TapClose = {
            GestureRange:new{
                ges = "tap",
                range = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() },
            },
        }
    end
    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
    end

    local padding = Size.padding.large
    local width = math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * 0.92)
    local inner = width - 2 * padding
    local cover_w = math.floor(inner * 0.34)
    local aspect = tonumber(self.loan.product and self.loan.product.coverAspectRatio) or 0.65
    local cover_h = math.floor(cover_w / aspect)

    local text_w = inner
    local top = HorizontalGroup:new{ align = "top" }
    if self.cover_path then
        local ok, image = pcall(function()
            return ImageWidget:new{
                file = self.cover_path,
                width = cover_w,
                height = cover_h,
                scale_factor = 0,
                file_do_cache = false,
            }
        end)
        if ok and image then
            table.insert(top, image)
            table.insert(top, HorizontalSpan:new{ width = padding })
            text_w = inner - cover_w - padding
        end
    end
    table.insert(top, TextBoxWidget:new{
        text = self:metadataText(),
        face = Font:getFace("cfont", 18),
        width = text_w,
    })

    local content = VerticalGroup:new{ align = "left", top }

    local summary = stripHtml(self.loan.product and self.loan.product.summary)
    if summary and summary ~= "" then
        table.insert(content, VerticalSpan:new{ width = padding })
        table.insert(content, LineWidget:new{
            dimen = Geom:new{ w = inner, h = Size.line.thin },
            background = Blitbuffer.COLOR_DARK_GRAY,
        })
        table.insert(content, VerticalSpan:new{ width = padding })
        table.insert(content, ScrollTextWidget:new{
            text = summary,
            face = Font:getFace("cfont", 17),
            width = inner,
            height = math.floor(Screen:getHeight() * 0.25),
            dialog = self,
        })
    end

    local rows = {}
    for _i, row in ipairs(self.buttons or {}) do
        local new_row = {}
        for _j, button in ipairs(row) do
            table.insert(new_row, {
                text = button.text,
                enabled = button.enabled ~= false,
                callback = function()
                    UIManager:close(self)
                    if button.callback then button.callback() end
                end,
            })
        end
        table.insert(rows, new_row)
    end
    table.insert(rows, {{
        text = _("Close"),
        callback = function() UIManager:close(self) end,
    }})

    local frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        radius = Size.radius.window,
        padding = padding,
        padding_bottom = 0,
        VerticalGroup:new{
            align = "left",
            content,
            VerticalSpan:new{ width = padding },
            ButtonTable:new{
                width = inner,
                buttons = rows,
                zero_sep = true,
                show_parent = self,
            },
        },
    }
    self.movable = MovableContainer:new{ frame }
    self[1] = CenterContainer:new{
        dimen = Screen:getSize(),
        self.movable,
    }
end

function LoanDetails:onShow()
    UIManager:setDirty(self, function() return "ui", self.movable.dimen end)
end

function LoanDetails:onCloseWidget()
    UIManager:setDirty(nil, function() return "flashui", self.movable.dimen end)
end

function LoanDetails:onTapClose(arg, ges)
    if ges.pos:notIntersectWith(self.movable.dimen) then
        UIManager:close(self)
    end
    return true
end

function LoanDetails:onClose()
    UIManager:close(self)
    return true
end

return LoanDetails
