-- A tour of the plugin views. Type "demo:" in zenkai and pick one.

local fruits = {
    { name = "Apple", icon = "🍎", origin = "Central Asia", calories = 52,
      notes = "Crisp and sweet. Keeps for weeks in a cool place." },
    { name = "Banana", icon = "🍌", origin = "Southeast Asia", calories = 89,
      notes = "Ripens fast next to apples, which give off ethylene." },
    { name = "Cherry", icon = "🍒", origin = "Europe and West Asia", calories = 50,
      notes = "Sour cherries are for baking, sweet ones for eating." },
    { name = "Kiwi", icon = "🥝", origin = "China", calories = 61,
      notes = "More vitamin C by weight than an orange." },
}

local function fruit_markdown(fruit)
    return "# " .. fruit.icon .. " " .. fruit.name .. "\n\n" .. fruit.notes ..
        "\n\n| | |\n|---|---|\n| Origin | " .. fruit.origin .. " |\n| Calories | " ..
        fruit.calories .. " per 100 g |"
end

local function detail_view()
    api.push_view({
        type = "detail",
        title = "About plugin views",
        markdown = [[
# Plugin views

Plugins can open **views** on top of the launcher with `api.push_view`:

- `detail`: Markdown like this, with a metadata column
- `list`: items with subtitles, actions and an optional detail pane
- `grid`: tiles with icons, emoji or colors
- `form`: text, text areas, dropdowns and checkboxes

Press **Esc** to go back, **Ctrl+K** for actions.

```lua
api.push_view({ type = "detail", markdown = "# Hello" })
```
]],
        metadata = {
            { label = "Views", value = "detail, list, grid, form" },
            { label = "Back", value = "Esc" },
            { label = "Actions", value = "Ctrl+K, Ctrl+1 … Ctrl+0" },
        },
        actions = {
            { title = "Copy example", icon = "edit-copy", run = function()
                api.copy_text('api.push_view({ type = "detail", markdown = "# Hello" })')
                api.toast("Copied the example", "success")
            end },
        },
    })
end

local function list_view()
    local items = {}
    for _, fruit in ipairs(fruits) do
        items[#items + 1] = {
            title = fruit.name,
            subtitle = fruit.calories .. " kcal",
            glyph = fruit.icon,
            keywords = fruit.origin,
            detail = fruit_markdown(fruit),
            on_select = function()
                api.push_view({ type = "detail", title = fruit.name, markdown = fruit_markdown(fruit) })
            end,
            actions = {
                { title = "Copy name", icon = "edit-copy", run = function()
                    api.copy_text(fruit.name)
                    api.toast("Copied " .. fruit.name, "success")
                end },
            },
        }
    end
    api.push_view({ type = "list", title = "Fruit", placeholder = "Filter fruit", items = items })
end

local emoji = {
    { "😀", "grinning face" }, { "😂", "tears of joy" }, { "😍", "heart eyes" }, { "🤔", "thinking" },
    { "😎", "sunglasses" }, { "🥳", "party" }, { "😴", "sleeping" }, { "🤯", "mind blown" },
    { "👍", "thumbs up" }, { "👏", "clapping" }, { "🙏", "folded hands" }, { "💪", "flexed biceps" },
    { "🔥", "fire" }, { "✨", "sparkles" }, { "🎉", "party popper" }, { "❤️", "red heart" },
    { "🚀", "rocket" }, { "🌈", "rainbow" }, { "☕", "hot beverage" }, { "🍕", "pizza" },
}

local function emoji_grid()
    local items = {}
    for _, entry in ipairs(emoji) do
        items[#items + 1] = {
            title = entry[2], glyph = entry[1], keywords = entry[2],
            on_select = function()
                api.copy_text(entry[1])
                api.toast("Copied " .. entry[1], "success")
            end,
        }
    end
    api.push_view({ type = "grid", title = "Emoji", placeholder = "Search emoji", columns = 6, items = items })
end

local colors = {
    { "#e5484d", "Red" }, { "#f76b15", "Orange" }, { "#ffc53d", "Amber" }, { "#46a758", "Green" },
    { "#12a594", "Teal" }, { "#0090ff", "Blue" }, { "#6e56cf", "Violet" }, { "#d6409f", "Pink" },
    { "#8d8d8d", "Gray" }, { "#1c2024", "Ink" },
}

local function color_grid()
    local items = {}
    for _, entry in ipairs(colors) do
        items[#items + 1] = {
            title = entry[2], subtitle = entry[1], color = entry[1], keywords = entry[1],
            on_select = function()
                api.copy_text(entry[1])
                api.toast("Copied " .. entry[1], "success")
            end,
        }
    end
    api.push_view({ type = "grid", title = "Colors", columns = 5, items = items })
end

local function note_form()
    api.push_view({
        type = "form",
        title = "New note",
        submit = "Save note",
        fields = {
            { id = "title", label = "Title", placeholder = "What is it about?", required = true },
            { id = "body", type = "textarea", label = "Note", placeholder = "Write something" },
            { id = "folder", type = "dropdown", label = "Folder", value = "work",
              options = { { value = "personal", title = "Personal" }, { value = "work", title = "Work" }, "Ideas" } },
            { id = "pinned", type = "checkbox", label = "Pin", placeholder = "Keep it at the top", value = false },
        },
        on_submit = function(values)
            api.replace_view({
                type = "detail",
                title = values.title,
                markdown = "# " .. values.title .. "\n\n" .. (values.body ~= "" and values.body or "*No text*"),
                metadata = {
                    { label = "Folder", value = values.folder },
                    { label = "Pinned", value = values.pinned and "Yes" or "No" },
                },
            })
            api.toast("Saved “" .. values.title .. "”", "success")
        end,
    })
end

local function live_search()
    local function results(text)
        local items = {}
        local n = tonumber(text)
        if n then
            for i = 1, 10 do
                items[#items + 1] = { title = n .. " × " .. i .. " = " .. n * i, subtitle = "times table" }
            end
        else
            items[1] = { title = "Type a number", subtitle = "on_search builds this list" }
        end
        return items
    end
    local view
    view = {
        type = "list", title = "Times tables", placeholder = "Type a number",
        items = results(""),
        on_search = function(text)
            view.items = results(text)
            api.replace_view(view)
        end,
    }
    api.push_view(view)
end

local entries = {
    { "Detail view", "Markdown with metadata and actions", "text-x-generic", detail_view },
    { "List with details", "Items, subtitles, a detail pane and actions", "view-list-details", list_view },
    { "Emoji grid", "Glyph tiles; Enter copies", "face-smile", emoji_grid },
    { "Color grid", "Color swatches; Enter copies the hex", "color-management", color_grid },
    { "Form", "Text, text area, dropdown and checkbox", "document-new", note_form },
    { "Live search", "on_search rebuilds the list as you type", "system-search", live_search },
    { "Toast", "A short message, nothing else", "dialog-information", function()
        api.toast("Hello from a plugin", "info")
    end },
}
local opened = {}

function on_query(query)
    opened = {}
    if query:sub(1, 5):lower() ~= "demo:" then return end
    local term = query:sub(6):match("^%s*(.-)%s*$"):lower()
    for _, entry in ipairs(entries) do
        if term == "" or entry[1]:lower():find(term, 1, true) then
            local id = api.add_result(entry[1], entry[2], entry[3], "NoReturn")
            if id then opened[id] = entry[4] end
        end
    end
end

function on_open(id)
    if opened[id] then opened[id]() end
end
