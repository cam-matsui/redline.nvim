local git = require('redline.git')
local M = {}
local inflight = {}

local function at_head(path, oid, cb)
    git.run({ 'rev-parse', '--verify', 'HEAD^{commit}' }, { cwd = path, silent = true }, function(lines)
        cb(lines and lines[1] == oid)
    end)
end

-- A linked checkout must resolve to the same repository as its parent.
local function common_dir(root, cb)
    git.run({ 'rev-parse', '--git-common-dir' }, { cwd = root, silent = true }, function(lines)
        local path = lines and lines[1]
        if path and not path:match('^/') and not path:match('^%a:') then
            path = vim.fs.joinpath(root, path)
        end
        cb(path and vim.uv.fs_realpath(path))
    end)
end

-- A managed directory is never removed or reset by this module. Resuming a
-- worktree intentionally preserves staged, unstaged and untracked content.
local function prepare(root, oid, key, common, cb)
    local repository = vim.fs.basename(common) == '.git' and vim.fs.dirname(common) or common
    local identity = vim.fn.sha256(repository .. '\n' .. key .. '\n' .. oid)
    local path = vim.fs.joinpath(vim.fn.stdpath('data'), 'redline', 'worktrees', identity)
    if inflight[path] then
        table.insert(inflight[path], cb)
        return
    end
    inflight[path] = { cb }
    local function finish(workspace, err)
        local listeners = inflight[path]
        inflight[path] = nil
        for _, listener in ipairs(listeners) do
            listener(workspace, err)
        end
    end
    local function verify()
        at_head(path, oid, function(ok)
            if not ok then
                finish(nil, 'Review worktree is not at the requested commit: ' .. path)
                return
            end
            git.run({ 'rev-parse', '--show-toplevel' }, { cwd = path, silent = true }, function(lines)
                if not lines or lines[1] ~= (vim.uv.fs_realpath(path) or path) then
                    finish(nil, 'Invalid review worktree: ' .. path)
                else
                    common_dir(path, function(actual)
                        if actual ~= common then
                            finish(nil, 'Review worktree belongs to a different repository: ' .. path)
                        else
                            finish({
                                root = vim.uv.fs_realpath(path) or path,
                                head_oid = oid,
                                managed = true,
                                key = identity,
                            })
                        end
                    end)
                end
            end)
        end)
    end
    local stat = vim.uv.fs_lstat(path)
    if stat then
        if stat.type ~= 'directory' then
            return finish(nil, 'Invalid worktree directory: ' .. path)
        end
        verify()
        return
    end
    vim.fn.mkdir(vim.fs.dirname(path), 'p', 448)
    git.raw({
        '-c',
        'core.hooksPath=' .. vim.fn.stdpath('data') .. '/redline/nonexistent-hooks',
        'worktree',
        'add',
        '--detach',
        path,
        oid,
    }, { cwd = root }, function(result)
        if result.code ~= 0 and not vim.uv.fs_stat(path) then
            finish(nil, vim.trim(result.stderr or 'Cannot create worktree'))
        else
            verify()
        end
    end)
end

function M.prepare(root, oid, key, cb)
    common_dir(root, function(common)
        if not common then
            return cb(nil, 'Cannot identify repository: ' .. root)
        end
        prepare(root, oid, key, common, cb)
    end)
end

function M.historical(root, oid, cb)
    at_head(root, oid, function(matches)
        if not matches then
            M.prepare(root, oid, 'history', cb)
            return
        end
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if vim.bo[buf].modified and require('redline.native').relative(root, vim.api.nvim_buf_get_name(buf)) then
                M.prepare(root, oid, 'history', cb)
                return
            end
        end
        git.raw({ 'status', '--porcelain=v1', '-z', '--untracked-files=all' }, { cwd = root }, function(out)
            if out.code == 0 and out.stdout == '' then
                cb({ root = root, head_oid = oid, managed = false, key = root })
            else
                M.prepare(root, oid, 'history', cb)
            end
        end)
    end)
end

return M
