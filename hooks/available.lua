local http = require("http")

local REPO = "https://github.com/vim/vim"

-- Release dates are only needed for versions near the minimum_release_age
-- cutoff (default 24h): mise never hides an undated version, so older tags
-- can stay undated. Dates are read from GitHub's tags Atom feed (10 tags per
-- page, no API token / rate limit; uncached pages can take ~2s each) until
-- this many days are covered. Raise MISE_VIM_DATE_WINDOW_DAYS if you set
-- minimum_release_age longer than the default window.
local DATE_WINDOW_DAYS = tonumber(os.getenv("MISE_VIM_DATE_WINDOW_DAYS") or "") or 3
local MAX_FEED_PAGES = math.max(1, math.ceil(DATE_WINDOW_DAYS * 1.5))
local TAGS_PER_PAGE = 10
local PARALLEL_PAGES = 5

local function parts(v)
    local t = {}
    for n in v:gmatch("%d+") do
        table.insert(t, tonumber(n))
    end
    return t
end

local function newer(pa, pb)
    for i = 1, math.max(#pa, #pb) do
        local x, y = pa[i] or -1, pb[i] or -1
        if x ~= y then
            return x > y
        end
    end
    return false
end

--- GETs all urls concurrently; returns responses by index (nil where a request failed).
local function get_all(urls)
    local responses, threads, failed = {}, {}, {}
    for i, url in ipairs(urls) do
        threads[i] = coroutine.create(function()
            responses[i] = http.try_get({ url = url })
        end)
    end

    -- mise's http functions yield while waiting for the network. Passing that
    -- yield on to mise's own executor, instead of blocking on one request, is
    -- what lets the requests overlap.
    while true do
        local waiting, pending = false, nil
        for i, thread in ipairs(threads) do
            if coroutine.status(thread) ~= "dead" then
                local ok, value = coroutine.resume(thread)
                if not ok then
                    table.insert(failed, i)
                elseif coroutine.status(thread) ~= "dead" then
                    waiting, pending = true, value
                end
            end
        end
        if not waiting then
            break
        end
        coroutine.yield(pending)
    end

    -- The above relies on undocumented mise behavior, so retry plainly.
    for _, i in ipairs(failed) do
        responses[i] = http.try_get({ url = urls[i] })
    end
    return responses
end

--- Returns { ["9.2.1302"] = "2026-11-05T21:52:12Z", ... } for recent tags.
--- `versions` must be sorted newest first, like the feed: page boundaries are
--- computed from it so that pages can be fetched concurrently.
--- Failures are not fatal: versions are then just listed without dates.
local function recent_tag_dates(versions)
    local dates = {}
    -- RFC 3339 UTC strings compare correctly as plain strings.
    local ok, oldest_wanted = pcall(os.date, "!%Y-%m-%dT%H:%M:%SZ", os.time() - DATE_WINDOW_DAYS * 86400)
    if not ok then
        oldest_wanted = nil
    end

    for first = 1, MAX_FEED_PAGES, PARALLEL_PAGES do
        local urls = {}
        for page = first, math.min(first + PARALLEL_PAGES - 1, MAX_FEED_PAGES) do
            local after = versions[(page - 1) * TAGS_PER_PAGE]
            if page > 1 and not after then
                break
            end
            table.insert(urls, REPO .. "/tags.atom" .. (after and ("?after=v" .. after) or ""))
        end

        local responses = get_all(urls)
        local last_date = nil
        for i = 1, #urls do
            local resp = responses[i]
            if resp and resp.status_code == 200 and resp.body then
                for entry in resp.body:gmatch("<entry>(.-)</entry>") do
                    local version = entry:match("<title>v([%d%.]+)</title>")
                    local date = entry:match("<updated>([^<]+)</updated>")
                    if version and date then
                        dates[version] = date
                        last_date = date
                    end
                end
            end
        end

        if not last_date or (oldest_wanted and last_date < oldest_wanted) then
            break
        end
    end
    return dates
end

--- Lists numeric release tags of vim/vim (v9.1.1234, v8.2.0000, v7.4 ...), newest first.
function PLUGIN:Available(ctx)
    -- The smart-HTTP ref advertisement that `git ls-remote` reads: every ref in
    -- one response (about 2.4 MB, mostly refs/pull/*), so no git binary and no
    -- API pagination or token needed. Peeled entries ("v9.1.0001^{}") don't
    -- match the pattern below.
    local resp, err = http.get({ url = REPO .. ".git/info/refs?service=git-upload-pack" })
    if err ~= nil or resp.status_code ~= 200 then
        error("failed to list vim tags: " .. tostring(err or resp.status_code))
    end
    local out = resp.body
    local versions = {}
    for tag in out:gmatch("refs/tags/v([%d%.]+)%s") do
        -- the pattern already skips tags with letters such as "7.0b01"
        if tag:match("^%d+%.%d+[%.%d]*$") then
            table.insert(versions, tag)
        end
    end
    -- Parse each version once: parsing inside the comparator dominates the sort.
    local keys = {}
    for _, v in ipairs(versions) do
        keys[v] = parts(v)
    end
    table.sort(versions, function(a, b)
        return newer(keys[a], keys[b])
    end)

    local dates = recent_tag_dates(versions)
    local result = {}
    for _, v in ipairs(versions) do
        table.insert(result, { version = v, created_at = dates[v] })
    end
    return result
end
