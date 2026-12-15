---Working tree vs HEAD — "what did the agent just change".

local source = require('redline.source')

local M = {}

---@param root string
---@param cb fun(src: redline.Source)
function M.create(root, cb)
    local git = require('redline.git')
    git.resolve(root, 'HEAD', function(oid)
        if oid then
            cb(source.local_source('worktree', 'worktree vs HEAD', oid, root))
        else
            git.empty_tree(root, function(empty)
                if empty then
                    cb(source.local_source('worktree', 'worktree vs HEAD', empty, root))
                end
            end)
        end
    end)
end

return M
