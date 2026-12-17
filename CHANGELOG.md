# Changelog

All notable changes to this gem are listed here. It follows [semantic versioning](https://semver.org). Before 1.0, a minor version can change the interface.

## 0.1.0 (not yet released)

First version.

- Pace emails under one or more shared limits, such as 12 per second and 50,000 per day.
- Spread emails evenly or let them go in bursts, for each limit with `mode`, or by default with `spaced_up_to`.
- Keep part of a limit for urgent mail with `reserve` and `pace_priority`.
- Publish events, and show what is used with `ActionMailerPacer.usage`.
- Keep the count in Redis, or in PostgreSQL, MySQL or SQLite.
- Put delivery jobs back in the queue when the wait is long, each for its own time.
- Wait inside Active Job and native Sidekiq jobs, and only count outside jobs.
- Keep sending when the store fails.
