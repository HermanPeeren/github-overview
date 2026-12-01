# GitHub Overview

A local page with all open issues and pull requests that concern you on GitHub, each with a short
note on what it needs: a rebase, a failing CI run, a review, a reply. Issues and pull requests
closed or merged in the last 14 days are listed too.

The list is in four groups: open pull requests, open issues, closed pull requests, closed issues;
within each group the most recently created first. Click a column header to sort otherwise.

For Windows; uses the [GitHub CLI](https://cli.github.com) (`gh`) you are already logged in with,
so no token to manage.

## Install

```powershell
gh auth login                      # once, if gh is not logged in yet
git clone https://github.com/HermanPeeren/github-overview
cd github-overview
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

This creates:

- a **GitHub Overview** icon on the desktop: refreshes the data and opens the page in your browser;
- the same shortcut in the Startup folder, so the page opens when you log in;
- a scheduled task **GitHub Overview refresh** that regenerates the page every 15 minutes
  (`-IntervalMinutes` to change). An open page reloads itself every 5 minutes and keeps its filter.

Remove everything with `.\install.ps1 -Uninstall`.

## What is listed

| Role               | Search                                             |
|--------------------|----------------------------------------------------|
| Mine               | pull requests and issues you opened                |
| Review requested   | pull requests that ask for your review             |
| Assigned           | issues and pull requests assigned to you           |
| My repo            | everything open in your own repositories           |

Closed or merged in the last 14 days (`$closedDays` in `GitHubOverview.ps1`) for Mine, Assigned
and My repo.

## What's needed

| Colour | Notes                                                                                     |
|--------|-------------------------------------------------------------------------------------------|
| Red    | merge conflicts (rebase), CI failing, changes requested                                   |
| Orange | branch behind its base, your review requested, contribution to review, last comment by someone else, unanswered issue |
| Blue   | CI running, waiting for review, assigned to you                                           |
| Green  | ready to merge                                                                            |
| Grey   | draft, no response yet, stale (no activity for 90 days)                                   |
| Purple | merged                                                                                    |

The notes come from fixed rules in `Get-Notes` in `GitHubOverview.ps1`.

## How it works

`GitHubOverview.ps1` runs the searches in parallel with `gh api graphql` (the query is in
`search.graphql`), derives the notes, and writes a self-contained `overview.html` next to the
script. The page has filters (needs action, pull requests, issues, recently closed), a search box,
and sortable columns; it follows the system's light or dark mode. A refresh takes a few seconds;
when started from the icon, the browser shows the previous page with a "Refreshing" banner until
the new one is written.

Run it by hand with `.\GitHubOverview.ps1` (open the page) or `.\GitHubOverview.ps1 -NoOpen`
(only regenerate); `-Verbose` shows timings.
