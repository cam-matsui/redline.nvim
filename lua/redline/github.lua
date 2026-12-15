-- GraphQL boundary. Normalized model records do not leak field casing or
-- conflate comment IDs, thread IDs, and pending review IDs.
local gh = require('redline.gh')
local M = {}

function M.gql(pr, query, variables, activity, label, cb)
    local args = { 'api', 'graphql', '--hostname', pr.host or 'github.com', '--input', '-' }
    gh.run(args, {
        cwd = pr.workspace,
        activity = activity,
        label = label,
        stdin = vim.json.encode({ query = query, variables = variables }),
    }, function(out, err, process)
        local payload = out or (process and process.stdout) or ''
        local ok, result = pcall(vim.json.decode, payload)
        if ok and type(result) == 'table' and type(result.errors) == 'table' and #result.errors > 0 then
            local messages = vim.tbl_map(function(e)
                return e.message or 'GraphQL error'
            end, result.errors)
            local message = table.concat(messages, '; ')
            local limited = message:lower():find('rate limit', 1, true)
            local unknown = result.data ~= nil and result.data ~= vim.NIL and next(result.data) ~= nil
            cb(nil, message, unknown, limited and 60000 or nil)
            return
        end
        if not out then
            local status = process and tonumber((process.stderr or ''):match('HTTP (%d+)'))
            local limited = status == 429 or err and err:lower():find('rate limit', 1, true)
            cb(nil, err or 'GitHub request failed', not status or status >= 500, limited and 60000 or nil)
            return
        end
        if not ok or type(result) ~= 'table' then
            cb(nil, 'Unrecognized GitHub response', true)
            return
        end
        if not result.data or result.data == vim.NIL then
            cb(nil, 'GitHub returned no data', true)
            return
        end
        cb(result.data)
    end)
end

local function value(v)
    if v ~= vim.NIL then
        return v
    end
end

local body_fields = [[id body state createdAt updatedAt author { login } url viewerCanUpdate viewerCanDelete
    pullRequestReview { id } replyTo { id }]]
local thread_fields = [[id path diffSide startDiffSide line startLine originalLine originalStartLine isResolved
    isOutdated subjectType viewerCanReply viewerCanResolve viewerCanUnresolve]]

local function page_info(connection)
    return connection
        and connection.pageInfo
        and connection.pageInfo.hasNextPage
        and value(connection.pageInfo.endCursor)
end

function M.threads(pr, cb)
    local comments, cursor = {}, nil
    local function append(thread, page)
        for _, c in ipairs(page.nodes or {}) do
            local author = value(c.author)
            local reply = value(c.replyTo)
            local review = value(c.pullRequestReview)
            comments[#comments + 1] = {
                id = c.id,
                path = thread.path,
                side = thread.diffSide,
                subject_type = thread.subjectType,
                line = value(thread.line),
                start_line = value(thread.startLine),
                start_side = value(thread.startDiffSide),
                original_line = value(thread.originalLine),
                original_start_line = value(thread.originalStartLine),
                is_outdated = thread.isOutdated,
                is_resolved = thread.isResolved,
                viewer_can_reply = thread.viewerCanReply,
                viewer_can_resolve = thread.viewerCanResolve,
                viewer_can_unresolve = thread.viewerCanUnresolve,
                body = c.body,
                kind = c.body:find('```suggestion', 1, true) and 'suggestion' or 'comment',
                state = c.state == 'PENDING' and 'pending' or 'submitted',
                remote = {
                    thread_id = thread.id,
                    node_id = c.id,
                    review_id = review and review.id,
                    in_reply_to = reply and reply.id,
                    author = author and author.login or 'unknown',
                    created_at = c.createdAt or '',
                    updated_at = c.updatedAt,
                    url = c.url,
                    can_update = c.viewerCanUpdate,
                    can_delete = c.viewerCanDelete,
                },
            }
        end
    end
    local function load()
        M.gql(
            pr,
            [[query($id:ID!, $after:String) { node(id:$id) { ... on PullRequest {
            reviewThreads(first:40, after:$after) { pageInfo { hasNextPage endCursor } nodes { ]]
                .. thread_fields
                .. [[
                comments(first:20) { pageInfo { hasNextPage endCursor } nodes { ]]
                .. body_fields
                .. [[ } }
            } } } } }]],
            { id = pr.node_id, after = cursor },
            'open',
            'Loading conversations',
            function(data, err)
                local thread_page = data and value(data.node) and data.node.reviewThreads
                if not thread_page then
                    cb(nil, err or 'No review threads')
                    return
                end
                local function next_thread(i)
                    local thread = thread_page.nodes[i]
                    if not thread then
                        cursor = page_info(thread_page)
                        if cursor then
                            load()
                        else
                            cb(comments)
                        end
                        return
                    end
                    local function add(page)
                        append(thread, page)
                        local after = page_info(page)
                        if not after then
                            next_thread(i + 1)
                            return
                        end
                        M.gql(
                            pr,
                            [[query($id:ID!, $after:String) { node(id:$id) { ... on PullRequestReviewThread {
                        comments(first:40, after:$after) { pageInfo { hasNextPage endCursor } nodes { ]]
                                .. body_fields
                                .. [[ } }
                    } } }]],
                            { id = thread.id, after = after },
                            'open',
                            'Loading replies',
                            function(res, e)
                                if not res or not value(res.node) then
                                    cb(nil, e or 'Could not load replies')
                                    return
                                end
                                add(res.node.comments)
                            end
                        )
                    end
                    add(thread.comments)
                end
                next_thread(1)
            end
        )
    end
    load()
end

-- Pending review discovery and a revision/account fence for every sync pass.
function M.pending(pr, cb, opts)
    local function viewer_done(data, err, uncertain)
        local viewer = data and value(data.viewer)
        if not viewer then
            cb(nil, err or 'No authenticated GitHub viewer', uncertain)
            return
        end
        M.gql(
            pr,
            [[query($id:ID!, $author:String!, $history:Boolean!) {
            node(id:$id) { ... on PullRequest { headRefOid baseRefOid state author { login }
                reviews(author:$author,states:[PENDING],first:2) { nodes { id state body viewerDidAuthor commit { oid } } }
                lastSubmitted: reviews(author:$author,states:[APPROVED,COMMENTED,CHANGES_REQUESTED,DISMISSED],last:1)
                    @include(if:$history) { nodes { id state body viewerDidAuthor commit { oid } } }
            } } }]],
            { id = pr.node_id, author = viewer.login, history = opts and opts.history or false },
            'sync',
            'Checking pending review',
            function(res, e, u)
                local node = res and value(res.node)
                if not node then
                    cb(nil, e or 'PR not available', u)
                    return
                end
                local reviews = node.reviews.nodes
                if #reviews > 1 then
                    cb(nil, 'Ambiguous pending reviews')
                    return
                end
                local history = value(node.lastSubmitted)
                if opts and opts.history and (not history or type(history.nodes) ~= 'table') then
                    cb(nil, 'Could not verify your previous review')
                    return
                end
                local review = reviews[1]
                local state = {
                    viewer = viewer,
                    head_oid = node.headRefOid,
                    base_oid = node.baseRefOid,
                    state = node.state,
                    author = value(node.author),
                    review = review,
                    last_submitted = history and value(history.nodes[1]),
                    comments = {},
                }
                if not review then
                    cb(state)
                    return
                end
                local function fetch(after)
                    M.gql(
                        pr,
                        [[query($id:ID!, $after:String) { node(id:$id) { ... on PullRequestReview {
                    id state body comments(first:75,after:$after) { pageInfo { hasNextPage endCursor }
                    nodes { id body path line startLine subjectType state updatedAt outdated viewerCanUpdate author { login } replyTo { id } originalCommit { oid } } }
                } } }]],
                        { id = review.id, after = after },
                        'sync',
                        'Loading pending drafts',
                        function(p, pe, pu)
                            local r = p and value(p.node)
                            if not r or r.state ~= 'PENDING' then
                                cb(nil, pe or 'The pending review was submitted or discarded', pu)
                                return
                            end
                            for _, c in ipairs(r.comments.nodes) do
                                state.comments[c.id] = c
                            end
                            local cursor = page_info(r.comments)
                            if cursor then
                                fetch(cursor)
                            else
                                state.review.body = r.body
                                cb(state)
                            end
                        end
                    )
                end
                fetch(nil)
            end
        )
    end
    M.gql(pr, 'query { viewer { id login } }', {}, 'sync', 'Checking GitHub account', viewer_done)
end

function M.comment(pr, id, cb)
    M.gql(
        pr,
        [[query($id:ID!) { node(id:$id) { ... on PullRequestReviewComment {
        id body updatedAt state viewerCanUpdate pullRequest { id } pullRequestReview { id }
    } } }]],
        { id = id },
        'thread',
        'Checking review comment',
        function(data, err)
            cb(data and value(data.node), err)
        end
    )
end

function M.review(pr, id, cb)
    M.gql(
        pr,
        [[query($id:ID!) { node(id:$id) { ... on PullRequestReview {
        id state body viewerDidAuthor commit { oid } pullRequest { id }
    } } }]],
        { id = id },
        'sync',
        'Verifying submitted review',
        function(result, err)
            cb(result and value(result.node), err)
        end
    )
end

local mutations = {
    start = {
        'addPullRequestReview',
        'AddPullRequestReviewInput',
        'pullRequestReview { id state viewerDidAuthor commit { oid } }',
    },
    create = {
        'addPullRequestReviewThread',
        'AddPullRequestReviewThreadInput',
        'thread { id comments(first:1) { nodes { ' .. body_fields .. ' } } }',
    },
    reply = {
        'addPullRequestReviewThreadReply',
        'AddPullRequestReviewThreadReplyInput',
        'comment { ' .. body_fields .. ' }',
    },
    update = {
        'updatePullRequestReviewComment',
        'UpdatePullRequestReviewCommentInput',
        'pullRequestReviewComment { ' .. body_fields .. ' }',
    },
    delete = {
        'deletePullRequestReviewComment',
        'DeletePullRequestReviewCommentInput',
        'pullRequestReviewComment { id }',
    },
    submit = { 'submitPullRequestReview', 'SubmitPullRequestReviewInput', 'pullRequestReview { id state }' },
    resolve = { 'resolveReviewThread', 'ResolveReviewThreadInput', 'thread { id isResolved }' },
    unresolve = { 'unresolveReviewThread', 'UnresolveReviewThreadInput', 'thread { id isResolved }' },
}

function M.mutate(pr, action, input, cb, guard)
    local def = assert(mutations[action], action)
    local kind = action == 'submit' and 'submit'
        or (action == 'resolve' or action == 'unresolve') and 'thread'
        or 'sync'
    local function send(done)
        M.gql(
            pr,
            ('mutation($input:%s!) { %s(input:$input) { %s } }'):format(def[2], def[1], def[3]),
            { input = input },
            kind,
            action == 'submit' and 'Submitting review'
                or kind == 'thread' and 'Updating thread'
                or 'Syncing pending review',
            function(data, err, uncertain, backoff)
                done(backoff)
                if not data or not value(data[def[1]]) then
                    cb(nil, err or 'No mutation result', uncertain ~= false)
                    return
                end
                local response = data[def[1]]
                if action == 'create' then
                    local thread = value(response.thread)
                    local c = thread and thread.comments and thread.comments.nodes and thread.comments.nodes[1]
                    if not c then
                        cb(nil, 'Missing pending comment ID', true)
                        return
                    end
                    c.thread_id = thread.id
                    cb(c)
                else
                    local item = value(
                        response.comment
                            or response.pullRequestReviewComment
                            or response.pullRequestReview
                            or response.thread
                    )
                    if item then
                        cb(item)
                    else
                        cb(nil, 'Missing result from GitHub', true)
                    end
                end
            end
        )
    end
    require('redline.github_queue').mutation(kind, function(done, waited)
        if not guard then
            return send(done)
        end
        guard(waited, function(ok, err)
            if ok then
                return send(done)
            end
            done()
            cb(nil, err, false, true)
        end)
    end)
end

function M.stack(pr, cb)
    local sorted = {}
    local function load(after)
        M.gql(
            pr,
            [[query($id:ID!, $after:String) { node(id:$id) { ... on PullRequest {
          stackEntry { position } stack { number size baseRefName entries(first:40,after:$after) {
            pageInfo { hasNextPage endCursor } nodes { position pullRequest { number title url isDraft state reviewDecision } }
          } }
        } } }]],
            { id = pr.node_id, after = after },
            'metadata',
            'Loading PR stack',
            function(data, err)
                local node = data and value(data.node)
                if not node then
                    cb(nil, err or 'Stack unavailable')
                    return
                end
                local stack = value(node.stack)
                if not stack then
                    cb(false)
                    return
                end
                vim.list_extend(sorted, stack.entries.nodes)
                local cursor = page_info(stack.entries)
                if cursor then
                    load(cursor)
                    return
                end
                stack.entries = sorted
                stack.position = value(node.stackEntry) and node.stackEntry.position or nil
                table.sort(stack.entries, function(a, b)
                    return a.position < b.position
                end)
                cb(stack)
            end
        )
    end
    load(nil)
end

return M
