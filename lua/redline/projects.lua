---Resolve a PR's local checkout without scanning the projects directory.
local git = require('redline.git')
local M = {}

function M.valid_name(name)
    return type(name) == 'string'
        and name ~= ''
        and name ~= '.'
        and name ~= '..'
        and name:lower() ~= '.git'
        and not name:find('[%z/\\:]')
end

local function realpath(path)
    local resolved = vim.uv.fs_realpath(path)
    return resolved and vim.fs.normalize(resolved, { expand_env = false })
end

local function beneath(root, path)
    return vim.startswith(path, root:gsub('/$', '') .. '/') and path ~= root
end

local function active_root(cwd)
    local configured = require('redline.config').get().projects_root
    if not configured then
        return nil, 'Set projects_root to use :Review pr <repository> <number>'
    end
    local root = realpath(configured)
    if not root or vim.fn.isdirectory(root) == 0 then
        return nil, 'Projects root is not a directory: ' .. configured
    end
    local here = realpath(cwd)
    if not here or (here ~= root and not beneath(root, here)) then
        return nil, 'Current directory is outside projects_root: ' .. configured
    end
    return root
end

local function checkout(root, name, cb)
    if not M.valid_name(name) then
        return cb(nil, 'Expected a project directory name, got: ' .. tostring(name))
    end
    local path = realpath(vim.fs.joinpath(root, name))
    if not path or not beneath(root, path) or vim.fn.isdirectory(path) == 0 then
        return cb(nil, 'Project is not a directory within projects_root: ' .. name)
    end
    git.root(function(top)
        -- A subdirectory of a repository is not itself a checkout.
        if not top or realpath(top) ~= path then
            return cb(nil, 'Project is not a Git checkout: ' .. name)
        end
        cb(path)
    end, true, path)
end

function M.named(cwd, name, cb)
    local root, err = active_root(cwd)
    if not root then
        return cb(nil, err)
    end
    checkout(root, name, cb)
end

function M.slug(pr)
    return (pr.host .. '/' .. pr.owner .. '/' .. pr.repo):lower()
end

function M.remote(root, pr, cb)
    local expected = M.slug(pr)
    git.run({ 'remote', '-v' }, { cwd = root, silent = true }, function(lines)
        for _, line in ipairs(lines or {}) do
            local name, url = line:match('^(%S+)%s+(%S+)%s+%(fetch%)$')
            if url then
                local slug = url:gsub('^%a[%w+.-]*://', '')
                    :gsub('^[^/@]+@', '')
                    :gsub(':', '/', 1)
                    :gsub('%.git/?$', '')
                    :gsub('/$', '')
                if slug:lower() == expected then
                    return cb(name)
                end
            end
        end
        cb(nil)
    end)
end

function M.for_url(cwd, pr, cb)
    local root = active_root(cwd)
    local checked = {}
    local function match(path, fallback)
        if not path or checked[path] then
            return fallback()
        end
        checked[path] = true
        M.remote(path, pr, function(remote)
            if remote then
                return cb(path, remote)
            end
            fallback()
        end)
    end
    local function current_checkout()
        git.root(function(top)
            match(top and realpath(top), function()
                cb(nil)
            end)
        end, true, cwd)
    end
    if not root then
        return current_checkout()
    end
    local alias = require('redline.config').get().repo_aliases[(pr.owner .. '/' .. pr.repo):lower()]
    local function same_name()
        checkout(root, pr.repo, function(path)
            match(path, current_checkout)
        end)
    end
    if alias and alias ~= pr.repo then
        checkout(root, alias, function(path)
            match(path, same_name)
        end)
    else
        same_name()
    end
end

return M
