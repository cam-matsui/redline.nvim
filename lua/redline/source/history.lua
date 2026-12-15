local git = require('redline.git')
local M = {}

local function parent_or_empty(root, oid, cb)
    git.raw({ 'cat-file', 'commit', oid }, { cwd = root }, function(out)
        if out.code ~= 0 then
            cb(nil)
            return
        end
        local headers = vim.split(out.stdout, '\n\n', { plain = true })[1]
        local parent = headers:match('\nparent (%x+)')
        if parent then
            cb(parent)
        else
            git.empty_tree(root, function(tree)
                cb(tree, true)
            end)
        end
    end)
end

function M.create(root, first, last, cb, inclusive)
    local kind = last and 'range' or 'commit'
    git.resolve(root, last or first, function(head)
        if not head then
            cb(nil, 'Unknown revision: ' .. (last or first))
            return
        end
        local function with_base(base, includes_root)
            if not base then
                cb(nil, 'Cannot resolve the comparison base')
                return
            end
            require('redline.workspace').historical(root, head, function(workspace, err)
                if not workspace then
                    cb(nil, err)
                    return
                end
                local title = kind == 'commit' and ('Commit ' .. head:sub(1, 8))
                    or ('Range ' .. base:sub(1, 8) .. '..' .. head:sub(1, 8))
                local source = require('redline.source').local_source(kind, title, base, workspace.root, head)
                source.base_oid, source.head_oid, source.workspace = base, head, workspace
                source.includes_root = includes_root
                cb(source)
            end)
        end
        if last then
            git.resolve(root, first, function(base)
                if not base then
                    with_base(nil)
                    return
                end
                git.raw({ 'merge-base', '--is-ancestor', base, head }, { cwd = root }, function(out)
                    if out.code ~= 0 or not inclusive and base == head then
                        cb(nil, 'A range must be nonempty and its base must be an ancestor of its tip')
                    elseif inclusive then
                        parent_or_empty(root, base, with_base)
                    else
                        with_base(base)
                    end
                end)
            end)
        else
            parent_or_empty(root, head, with_base)
        end
    end)
end

return M
