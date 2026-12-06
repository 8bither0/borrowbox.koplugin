local source = debug.getinfo(1, "S").source
local plugin_root = source:sub(1, 1) == "@" and source:sub(2):match("^(.*)/main%.lua$") or nil

if not plugin_root then
    error("BorrowBox: unable to determine plugin directory")
end

package.path = plugin_root .. "/?.lua;" .. package.path

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local Settings = require("borrowbox.settings")
local storage = require("borrowbox.storage")

local BorrowBox = WidgetContainer:extend{
    name = "borrowbox",
}

-- The plugin is re-created whenever KOReader switches between the file
-- browser and the reader; only check for ended loans once per session.
local expiry_checked = false

function BorrowBox:init()
    Settings.plugin = self
    self.ui.menu:registerToMainMenu(self)

    if not expiry_checked then
        expiry_checked = true
        -- Opt-in, offline: uses due dates recorded when loans were fetched.
        UIManager:scheduleIn(3, function()
            local ok, err = pcall(Settings.deleteExpiredBooks)
            if not ok then require("logger").warn("[BorrowBox] expiry check:", err) end
        end)
    end
end

function BorrowBox:deletePluginSettings()
    local ok, err = storage.deleteDataDirectory()
    if not ok then
        error(err or "Could not delete BorrowBox settings")
    end
end

function BorrowBox:addToMainMenu(menu_items)
    menu_items.borrowbox = {
        text = _("BorrowBox"),
        sorting_hint = "more_tools",
        sub_item_table_func = function()
            return Settings:getMenuItems()
        end,
    }
end

return BorrowBox
