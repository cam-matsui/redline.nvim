-- Export the working tree relative to the reviewed tip, never the author's
-- PR diff. No temporary index, no external diff drivers and no shell parsing.
local M = {}
function M.build(s, path, cb)
    local oid = s.pr and s.pr.head_oid or s.source.head_oid or s.source.base_oid
    local args = {
        '--literal-pathspecs',
        'diff',
        '--binary',
        '--full-index',
        '--no-ext-diff',
        '--no-textconv',
        '--no-color',
        '--src-prefix=a/',
        '--dst-prefix=b/',
        oid,
        '--',
    }
    if path then
        args[#args + 1] = path
    end
    require('redline.git').raw(args, { cwd = s.root }, function(result)
        if result.code ~= 0 then
            return cb(nil, result.stderr)
        end
        if result.stdout == '' then
            return cb(nil, 'No saved tracked changes to export')
        end
        cb(result.stdout)
    end)
end

function M.open(s, path)
    M.build(s, path, function(bytes, err)
        if s.closed or require('redline.session').current ~= s then
            return
        end
        if not bytes then
            return vim.notify('redline: ' .. err, vim.log.levels.WARN)
        end
        local lines = vim.split(bytes:gsub('\n$', ''), '\n', { plain = true })
        local buf = require('redline.ui.overview').show(lines, {}, ' Saved tracked changes · :write {path} to export ')
        vim.bo[buf].filetype, vim.bo[buf].fileformat = 'diff', 'unix'
        vim.notify('redline: excludes untracked files and unsaved buffer edits')
    end)
end
return M
