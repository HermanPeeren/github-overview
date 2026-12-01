<#
    GitHub overview: open issues and pull requests that concern you, with a short note
    on what each one needs (rebase, failing CI, review, reply, ...).

    Fetches the data with the GitHub CLI (gh), writes overview.html next to this script
    and opens it in the default browser. Use -NoOpen to only regenerate the page.
#>
[CmdletBinding()]
param(
    [switch]$NoOpen
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false

$here      = Split-Path -Parent $MyInvocation.MyCommand.Path
$queryFile = Join-Path $here 'search.graphql'
$outFile   = Join-Path $here 'overview.html'
$staleDays = 90
$closedDays = 14   # show issues/PRs closed or merged within this many days

function Encode([string]$s) { [System.Net.WebUtility]::HtmlEncode($s) }

function Write-Page([string]$html) {
    [System.IO.File]::WriteAllText($outFile, $html, (New-Object System.Text.UTF8Encoding $false))
}

function Invoke-GhSearch([string]$q, [string]$after) {
    $ghArgs = @('api', 'graphql', '-F', "query=@$queryFile", '-f', "q=$q")
    if ($after) { $ghArgs += @('-f', "after=$after") }
    $json = & gh @ghArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "gh api graphql failed for '$q': $json" }
    return ($json -join "`n") | ConvertFrom-Json
}

# Runs all searches at once (first page in parallel processes), then follows further pages.
function Invoke-Searches($queries) {
    $procs = @{}
    foreach ($key in $queries.Keys) {
        $tmp = [System.IO.Path]::GetTempFileName()
        $err = [System.IO.Path]::GetTempFileName()
        $argLine = 'api graphql -F "query=@{0}" -f "q={1}"' -f $queryFile, $queries[$key]
        $p = Start-Process gh -ArgumentList $argLine -NoNewWindow -PassThru `
            -RedirectStandardOutput $tmp -RedirectStandardError $err
        $null = $p.Handle   # without this, ExitCode stays empty in Windows PowerShell 5.1
        $procs[$key] = @{ P = $p; Out = $tmp; Err = $err }
    }
    $results = [ordered]@{}
    foreach ($key in $queries.Keys) {
        $x = $procs[$key]
        $x.P.WaitForExit()
        $out = [System.IO.File]::ReadAllText($x.Out, [System.Text.Encoding]::UTF8)
        $errText = [System.IO.File]::ReadAllText($x.Err)
        Remove-Item $x.Out, $x.Err -ErrorAction SilentlyContinue
        if ($x.P.ExitCode -ne 0 -or -not $out) { throw "gh api graphql failed for '$($queries[$key])': $errText" }
        $res = $out | ConvertFrom-Json
        $all = @($res.data.search.nodes | Where-Object { $_ -and $_.url })
        while ($res.data.search.pageInfo.hasNextPage) {
            $res = Invoke-GhSearch $queries[$key] $res.data.search.pageInfo.endCursor
            $all += @($res.data.search.nodes | Where-Object { $_ -and $_.url })
        }
        $results[$key] = $all
    }
    return $results
}

# Shows the previous page with a "refreshing" banner that reloads itself until the new page is written.
function Show-Refreshing {
    if (Test-Path $outFile) {
        $old = [System.IO.File]::ReadAllText($outFile, [System.Text.Encoding]::UTF8)
        $old = $old -replace '<!--refresh-->', '<meta http-equiv="refresh" content="2">'
        $old = $old -replace '<!--banner-->', '<div class="banner">Refreshing&hellip; this page reloads by itself in a few seconds.</div>'
    } else {
        $old = '<!doctype html><meta charset="utf-8"><meta http-equiv="refresh" content="2"><title>GitHub Overview</title>' +
            '<body style="font-family:sans-serif;padding:40px;color:#656d76">Loading GitHub overview&hellip;</body>'
    }
    Write-Page $old
}

function Format-Age([datetime]$when) {
    $span = (Get-Date) - $when.ToLocalTime()
    if ($span.TotalMinutes -lt 60) { return '{0} min ago' -f [int]$span.TotalMinutes }
    if ($span.TotalHours -lt 24)   { return '{0} h ago' -f [int]$span.TotalHours }
    if ($span.TotalDays -lt 60)    { return '{0} days ago' -f [int]$span.TotalDays }
    return $when.ToLocalTime().ToString('yyyy-MM-dd')
}

# Severity: 3 = action needed (red), 2 = attention (orange), 1 = waiting/info (blue),
# 0 = fine (green), -1 = neutral (grey)
function New-Note([int]$sev, [string]$text) { [pscustomobject]@{ Sev = $sev; Text = $text } }

function Get-Notes($item, [string]$me) {
    $notes = @()
    $mine   = $item.author -and $item.author.login -eq $me
    $myRepo = $item.repository.nameWithOwner -like "$me/*"
    $last   = $item.comments.nodes | Select-Object -First 1
    $lastByOther = $last -and $last.author -and $last.author.login -ne $me

    if ($item.state -ne 'OPEN') {
        $when = Format-Age ([datetime]$item.closedAt)
        if ($item.merged) { return @(New-Note -2 "Merged $when") }
        if ($item.__typename -eq 'PullRequest') { return @(New-Note -3 "Closed without merge $when") }
        switch ($item.stateReason) {
            'NOT_PLANNED' { return @(New-Note -3 "Closed as not planned $when") }
            'DUPLICATE'   { return @(New-Note -3 "Closed as duplicate $when") }
            default       { return @(New-Note -2 "Closed (completed) $when") }
        }
    }

    if ($item.__typename -eq 'PullRequest') {
        $base   = $item.baseRefName
        $checks = $null
        $c = $item.commits.nodes | Select-Object -First 1
        if ($c -and $c.commit.statusCheckRollup) { $checks = $c.commit.statusCheckRollup.state }
        $requested = @($item.reviewRequests.nodes | ForEach-Object { $_.requestedReviewer.login }) -contains $me
        $reviewedByMe = @($item.latestReviews.nodes | Where-Object { $_.author -and $_.author.login -eq $me }).Count -gt 0

        if ($item.isDraft) { $notes += New-Note -1 'Draft: finish and mark ready for review' }

        if ($item.mergeable -eq 'CONFLICTING' -or $item.mergeStateStatus -eq 'DIRTY') {
            $notes += New-Note 3 "Merge conflicts: rebase on $base"
        } elseif ($item.mergeStateStatus -eq 'BEHIND') {
            $notes += New-Note 2 "Behind $base`: rebase / update branch"
        } elseif ($item.mergeable -eq 'UNKNOWN') {
            $notes += New-Note -1 'Mergeability still being computed (refresh later)'
        }

        switch ($checks) {
            { $_ -in 'FAILURE', 'ERROR' } { $notes += New-Note 3 'CI failing' }
            { $_ -in 'PENDING', 'EXPECTED' } { $notes += New-Note 1 'CI running' }
        }

        if ($item.reviewDecision -eq 'CHANGES_REQUESTED') {
            if ($mine) { $notes += New-Note 3 'Changes requested: address review' }
            else { $notes += New-Note 1 'Changes requested from author' }
        }
        if ($requested) {
            $notes += New-Note 2 'Your review is requested'
        } elseif ($myRepo -and -not $mine -and -not $item.isDraft -and -not $reviewedByMe) {
            $notes += New-Note 2 'Contribution to your repo: review it'
        }
        if ($mine -and $item.reviewDecision -eq 'REVIEW_REQUIRED' -and -not $item.isDraft) {
            $notes += New-Note 1 'Waiting for review'
        }

        $mergeOk  = $item.mergeStateStatus -in 'CLEAN', 'HAS_HOOKS'
        $checksOk = (-not $checks) -or $checks -eq 'SUCCESS'
        if (-not $item.isDraft -and $mergeOk -and $checksOk -and $item.reviewDecision -ne 'CHANGES_REQUESTED' -and $item.reviewDecision -ne 'REVIEW_REQUIRED') {
            if ($item.repository.viewerCanAdminister) { $notes += New-Note 0 'Ready to merge' }
            else { $notes += New-Note 0 'Ready: waiting for maintainer to merge' }
        }
    } else {
        $assignedToMe = @($item.assignees.nodes | ForEach-Object { $_.login }) -contains $me
        if ($assignedToMe) { $notes += New-Note 1 'Assigned to you' }
        if ($item.comments.totalCount -eq 0) {
            if (-not $mine) { $notes += New-Note 2 'Not answered yet' }
            else { $notes += New-Note -1 'No response yet' }
        }
    }

    if ($lastByOther -and ($mine -or $myRepo)) {
        $when = Format-Age ([datetime]$last.createdAt)
        $notes += New-Note 2 ("Last comment by {0} ({1}): reply?" -f $last.author.login, $when)
    }

    $idle = ((Get-Date) - ([datetime]$item.updatedAt).ToLocalTime()).TotalDays
    if ($idle -gt $staleDays) { $notes += New-Note -1 ("Stale: no activity for {0} days" -f [int]$idle) }

    if ($notes.Count -eq 0) { $notes += New-Note -1 'Nothing pending' }
    return $notes
}

Write-Verbose ('{0:HH:mm:ss.fff} start' -f (Get-Date))
if (-not $NoOpen) {
    # Interactive run: show the old page with a banner right away. Background runs (-NoOpen,
    # the scheduled task) just replace the page; an open page reloads itself every 5 minutes.
    Show-Refreshing
    Write-Verbose ('{0:HH:mm:ss.fff} refreshing page written' -f (Get-Date))
    Start-Process $outFile
}

try {
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { throw 'GitHub CLI (gh) not found on PATH.' }
    Write-Verbose ('{0:HH:mm:ss.fff} gh found' -f (Get-Date))
    $me = (& gh api user --jq .login 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "gh is not logged in: $me (run: gh auth login)" }
    $me = "$me".Trim()
    Write-Verbose ('{0:HH:mm:ss.fff} user' -f (Get-Date))

    $searches = [ordered]@{
        'Mine'             = 'is:open is:pr author:@me archived:false'
        'Review requested' = 'is:open is:pr review-requested:@me archived:false'
        'My issue'         = 'is:open is:issue author:@me archived:false'
        'Assigned'         = 'is:open assignee:@me archived:false'
        'My repo'          = "is:open user:$me archived:false"
    }
    $since = (Get-Date).AddDays(-$closedDays).ToString('yyyy-MM-dd')
    $searches['Mine (closed)']     = "is:closed author:@me closed:>=$since"
    $searches['Assigned (closed)'] = "is:closed assignee:@me closed:>=$since"
    $searches['My repo (closed)']  = "is:closed user:$me closed:>=$since"

    Write-Verbose ('{0:HH:mm:ss.fff} searching' -f (Get-Date))
    $found = Invoke-Searches $searches
    Write-Verbose ('{0:HH:mm:ss.fff} searched' -f (Get-Date))
    $items = [ordered]@{}
    foreach ($key in $searches.Keys) {
        $role = $key -replace ' \(closed\)$', ''
        foreach ($n in $found[$key]) {
            if (-not $items.Contains($n.url)) {
                $items[$n.url] = [pscustomobject]@{ Node = $n; Roles = New-Object System.Collections.Generic.List[string] }
            }
            $r = if ($role -eq 'My issue') { 'Mine' } else { $role }
            if (-not $items[$n.url].Roles.Contains($r)) { $items[$n.url].Roles.Add($r) }
        }
    }

    $rows = foreach ($entry in $items.Values) {
        $n = $entry.Node
        $notes = @(Get-Notes $n $me | Sort-Object Sev -Descending)
        [pscustomobject]@{
            Node    = $n
            Roles   = $entry.Roles
            Notes   = $notes
            MaxSev  = ($notes | Measure-Object Sev -Maximum).Maximum
            Updated = ([datetime]$n.updatedAt).ToLocalTime()
            Created = ([datetime]$n.createdAt).ToLocalTime()
            # 0 open PRs, 1 open issues, 2 closed PRs, 3 closed issues
            Group   = $(if ($n.state -eq 'OPEN') { 0 } else { 2 }) + $(if ($n.__typename -eq 'PullRequest') { 0 } else { 1 })
        }
    }
    Write-Verbose ('{0:HH:mm:ss.fff} notes done' -f (Get-Date))
    # Open PRs, open issues, closed PRs, closed issues; within each group the newest first.
    $rows = @($rows | Sort-Object Group, @{ Expression = 'Created'; Descending = $true })

    $sevClass = @{ 3 = 'red'; 2 = 'orange'; 1 = 'blue'; 0 = 'green'; -1 = 'grey'; -2 = 'merged'; -3 = 'closed' }
    $sb = New-Object System.Text.StringBuilder
    $groupNames = @('Open pull requests', 'Open issues',
        "Pull requests closed or merged in the last $closedDays days", "Issues closed in the last $closedDays days")
    foreach ($g in 0..3) {
      $groupRows = @($rows | Where-Object { $_.Group -eq $g })
      [void]$sb.AppendFormat('<tr class="group-head" data-head="{0}"><td colspan="7">{1} <span class="count">{2}</span></td></tr>',
          $g, (Encode $groupNames[$g]), $groupRows.Count)
      foreach ($row in $groupRows) {
        $n = $row.Node
        $isPr = $n.__typename -eq 'PullRequest'
        $kind = if ($isPr) { 'PR' } else { 'Issue' }
        $repo = $n.repository.nameWithOwner
        $labels = ($n.labels.nodes | ForEach-Object {
            '<span class="label" style="--lc:#{0}">{1}</span>' -f $_.color, (Encode $_.name)
        }) -join ''
        $branch = if ($isPr) { '<div class="sub">{0} &larr; {1}</div>' -f (Encode $n.baseRefName), (Encode $n.headRefName) } else { '' }
        $notesHtml = ($row.Notes | ForEach-Object {
            '<span class="note {0}">{1}</span>' -f $sevClass[[int]$_.Sev], (Encode $_.Text)
        }) -join ''
        $author = if ($n.author) { Encode $n.author.login } else { 'ghost' }
        [void]$sb.AppendFormat(
            '<tr data-kind="{0}" data-sev="{1}" data-updated="{2}" data-state="{16}" data-group="{17}" data-created="{18}">' +
            '<td class="repo"><a href="https://github.com/{3}">{4}</a></td>' +
            '<td><span class="kind {5}">{0}</span> <a href="{6}">#{7}</a></td>' +
            '<td class="title"><a href="{6}">{8}</a>{9}<div class="sub">by {10} {11}</div></td>' +
            '<td class="roles">{12}</td><td class="age">{19}</td><td class="age" title="{13}">{14}</td><td class="notes">{15}</td></tr>',
            $kind, $row.MaxSev, $row.Updated.ToString('o'), $repo, (Encode $repo), $kind.ToLower(), (Encode $n.url), $n.number,
            (Encode $n.title), $branch, $author, $labels, (Encode ($row.Roles -join ', ')),
            $row.Updated.ToString('yyyy-MM-dd HH:mm'), (Format-Age $row.Updated), $notesHtml,
            $(if ($n.state -eq 'OPEN') { 'open' } else { 'closed' }),
            $row.Group, $row.Created.ToString('o'), $row.Created.ToString('yyyy-MM-dd'))
      }
    }

    $open        = @($rows | Where-Object { $_.Node.state -eq 'OPEN' })
    $prCount     = @($open | Where-Object { $_.Node.__typename -eq 'PullRequest' }).Count
    $issueCount  = $open.Count - $prCount
    $actionCount = @($open | Where-Object { $_.MaxSev -ge 2 }).Count
    $closedCount = $rows.Count - $open.Count
    $body = $sb.ToString()
    if ($rows.Count -eq 0) { $body ='<tr><td colspan="7" class="empty">No open issues or pull requests. Enjoy!</td></tr>' }
    $summary = "$($open.Count) open &middot; $prCount PRs &middot; $issueCount issues &middot; <b>$actionCount need action</b> &middot; $closedCount closed/merged in the last $closedDays days"
    $generated = Get-Date -Format 'yyyy-MM-dd HH:mm'
} catch {
    $body = '<tr><td colspan="7" class="empty error">Could not load data: {0}</td></tr>' -f (Encode $_.Exception.Message)
    $summary = 'Error'
    $generated = Get-Date -Format 'yyyy-MM-dd HH:mm'
    $me = ''
}

$html = @"
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<!--refresh-->
<title>GitHub Overview</title>
<style>
:root { --bg:#f6f8fa; --card:#fff; --fg:#1f2328; --muted:#656d76; --line:#d0d7de; --link:#0969da;
  --red:#cf222e; --orange:#bc4c00; --blue:#0969da; --green:#1a7f37; --grey:#656d76; --purple:#8250df; }
@media (prefers-color-scheme: dark) { :root { --bg:#0d1117; --card:#161b22; --fg:#e6edf3; --muted:#8d96a0;
  --line:#30363d; --link:#4493f8; --red:#f85149; --orange:#db6d28; --blue:#4493f8; --green:#3fb950; --grey:#8d96a0; --purple:#ab7df8; } }
* { box-sizing:border-box; }
body { margin:0; padding:24px 16px; background:var(--bg); color:var(--fg);
  font:14px/1.45 -apple-system, "Segoe UI", Roboto, sans-serif; }
.wrap { max-width:1400px; margin:0 auto; }
header { display:flex; flex-wrap:wrap; gap:12px 24px; align-items:baseline; margin-bottom:16px; }
h1 { font-size:22px; margin:0; }
.summary, .gen { color:var(--muted); }
.controls { display:flex; flex-wrap:wrap; gap:8px; margin-bottom:12px; }
.controls button, .controls input { font:inherit; color:var(--fg); background:var(--card); border:1px solid var(--line);
  border-radius:6px; padding:5px 12px; cursor:pointer; }
.controls button.on { border-color:var(--link); color:var(--link); font-weight:600; }
.controls input { flex:1; min-width:200px; cursor:text; }
.table { overflow-x:auto; background:var(--card); border:1px solid var(--line); border-radius:8px; }
table { border-collapse:collapse; width:100%; }
th, td { text-align:left; padding:8px 10px; border-bottom:1px solid var(--line); vertical-align:top; }
th { font-size:12px; color:var(--muted); text-transform:uppercase; letter-spacing:.03em; cursor:pointer; user-select:none; white-space:nowrap; }
tr:last-child td { border-bottom:0; }
a { color:var(--link); text-decoration:none; } a:hover { text-decoration:underline; }
.title a { color:var(--fg); font-weight:600; }
.sub { color:var(--muted); font-size:12px; }
.repo, .age { white-space:nowrap; } .age { color:var(--muted); }
.roles { color:var(--muted); font-size:12px; }
.kind { display:inline-block; font-size:11px; font-weight:600; padding:1px 6px; border-radius:10px; border:1px solid var(--line); }
.kind.pr { color:var(--green); } .kind.issue { color:var(--blue); }
.label { display:inline-block; font-size:11px; padding:0 6px; margin-left:4px; border-radius:10px;
  border:1px solid var(--lc); color:var(--fg); background:color-mix(in srgb, var(--lc) 18%, transparent); }
.notes { min-width:260px; }
.note { display:inline-block; margin:1px 4px 3px 0; padding:2px 8px; border-radius:6px; font-size:12px; font-weight:600;
  border:1px solid currentColor; }
.note.red { color:var(--red); } .note.orange { color:var(--orange); } .note.blue { color:var(--blue); }
.note.green { color:var(--green); } .note.grey { color:var(--grey); font-weight:400; }
.note.merged { color:var(--purple); } .note.closed { color:var(--grey); }
tr[data-state="closed"] td { opacity:.65; } tr[data-state="closed"] .title a { text-decoration:line-through; font-weight:400; }
.banner { background:var(--blue); color:#fff; padding:8px 14px; border-radius:6px; margin-bottom:12px; font-weight:600; }
tr.group-head td { background:var(--bg); font-size:15px; font-weight:700; padding:18px 10px 8px; border-top:1px solid var(--line); }
tr.group-head:first-child td { border-top:0; padding-top:12px; }
tr.group-head .count { display:inline-block; min-width:22px; margin-left:6px; padding:0 7px; border-radius:10px; font-size:12px;
  text-align:center; color:var(--muted); border:1px solid var(--line); background:var(--card); font-weight:600; }
.empty { text-align:center; padding:32px; color:var(--muted); } .error { color:var(--red); }
</style>
</head>
<body>
<div class="wrap">
<!--banner-->
<header>
  <h1>GitHub overview <span class="gen">$(Encode $me)</span></h1>
  <span class="summary">$summary</span>
  <span class="gen">Generated $generated &middot; updated every 15 minutes; click the desktop icon to refresh now</span>
</header>
<div class="controls">
  <button data-f="all" class="on">All</button>
  <button data-f="action">Needs action</button>
  <button data-f="PR">Pull requests</button>
  <button data-f="Issue">Issues</button>
  <button data-f="closed">Recently closed</button>
  <input id="q" type="search" placeholder="Filter by repo, title, note...">
</div>
<div class="table"><table>
<thead><tr><th data-s="repo">Repository</th><th data-s="num">#</th><th data-s="title">Title</th><th>Role</th><th data-s="created">Created</th><th data-s="updated">Updated</th><th data-s="sev">What's needed</th></tr></thead>
<tbody id="rows">
$body
</tbody></table></div>
</div>
<script>
(function () {
  var filter = 'all', tbody = document.getElementById('rows'), q = document.getElementById('q');
  var grouped = true; // headings show while the list is in its four groups (sorted on Created)
  function apply() {
    var text = q.value.toLowerCase(), counts = {};
    Array.prototype.forEach.call(tbody.rows, function (r) {
      if (!r.dataset.kind) return;
      apply1(r, text);
      if (r.style.display !== 'none') counts[r.dataset.group] = (counts[r.dataset.group] || 0) + 1;
    });
    tbody.querySelectorAll('tr.group-head').forEach(function (h) {
      var n = counts[h.dataset.head] || 0;
      h.querySelector('.count').textContent = n;
      // hide headings when sorted on another column, and empty groups while a filter or search is active
      h.style.display = grouped && (n > 0 || (filter === 'all' && !text)) ? '' : 'none';
    });
  }
  function apply1(r, text) {
      var ok = filter === 'all' || (filter === 'action' ? +r.dataset.sev >= 2
        : filter === 'closed' ? r.dataset.state === 'closed' : r.dataset.kind === filter);
      if (ok && text) ok = r.textContent.toLowerCase().indexOf(text) >= 0;
      r.style.display = ok ? '' : 'none';
  }
  document.querySelectorAll('.controls button').forEach(function (b) {
    b.addEventListener('click', function () {
      document.querySelectorAll('.controls button').forEach(function (x) { x.classList.remove('on'); });
      b.classList.add('on'); filter = b.dataset.f; apply();
    });
  });
  q.addEventListener('input', apply);

  // Reload every 5 minutes to pick up the page the scheduled task wrote; keep filter, search and scroll.
  function load(k) { try { return sessionStorage.getItem(k); } catch (e) { return null; } }
  function save(k, v) { try { sessionStorage.setItem(k, v); } catch (e) {} }
  var f0 = load('gho-filter'), q0 = load('gho-q'), y0 = load('gho-y');
  if (f0) { var b0 = document.querySelector('.controls button[data-f="' + f0 + '"]'); if (b0) b0.click(); }
  if (q0) { q.value = q0; apply(); }
  if (y0) window.scrollTo(0, +y0);
  setInterval(function () {
    if (document.activeElement === q) return; // don't reload while typing
    save('gho-filter', filter); save('gho-q', q.value); save('gho-y', String(window.scrollY));
    location.reload();
  }, 300000);
  // The page starts as: open PRs, open issues, closed PRs, closed issues, each newest created first.
  // Sorting on Created keeps those groups; the other columns sort the whole list.
  var dir = { created: -1 };
  document.querySelectorAll('th[data-s]').forEach(function (th, i) {
    th.addEventListener('click', function () {
      var key = th.dataset.s, d = dir[key] = -(dir[key] || (key === 'sev' || key === 'updated' || key === 'created' ? 1 : -1));
      var rows = Array.prototype.slice.call(tbody.rows).filter(function (r) { return r.dataset.kind; });
      function val(r) {
        if (key === 'sev') return +r.dataset.sev;
        if (key === 'updated') return r.dataset.updated;
        if (key === 'created') return r.dataset.created;
        if (key === 'num') return +r.cells[1].textContent.replace(/\D/g, '');
        return r.cells[key === 'repo' ? 0 : 2].textContent.toLowerCase();
      }
      rows.sort(function (a, b) {
        if (key === 'created' && a.dataset.group !== b.dataset.group) return a.dataset.group < b.dataset.group ? -1 : 1;
        var x = val(a), y = val(b); return x < y ? -d : x > y ? d : 0;
      });
      grouped = key === 'created';
      var heads = tbody.querySelectorAll('tr.group-head');
      if (grouped) {
        // heading of each group, then that group's rows (rows are already sorted group by group)
        heads.forEach(function (h) {
          tbody.appendChild(h);
          rows.forEach(function (r) { if (r.dataset.group === h.dataset.head) tbody.appendChild(r); });
        });
      } else {
        rows.forEach(function (r) { tbody.appendChild(r); });
      }
      apply();
    });
  });
  apply();
})();
</script>
</body>
</html>
"@

Write-Page $html
