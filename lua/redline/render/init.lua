---Renderer registry. A renderer owns the session's windows/buffers and
---implements:
---
---  open(session)                        create the tab/window layout
---  show_file(session, pane, entry, base, head, pinned, opts)
---  close(session)                       tear the layout down
---
---Inline and native split use the same renderer and file buffers.

local M = {}

M.renderers = {
    inline = 'redline.render.split',
    split = 'redline.render.split',
}

---@param name string
function M.get(name)
    local mod = M.renderers[name]
    if not mod then
        error(('redline: unknown renderer %q'):format(name))
    end
    return require(mod)
end

return M
