# Changelog

All notable changes to this gem are listed here. It follows [semantic versioning](https://semver.org).

## 1.0.0 (not released yet)

- Add `pace_expiry`, which drops an email that cannot go out in time, such as a login code, and publishes the `expired` event.
- Add `throttled_by`, which pauses a limit in all processes when the provider says "too fast", puts the email back in the queue and publishes the `throttled` event. Not set by default.
- **Can break your app:** raise an error when two mailers use the same name with different limits. Before, each kept to its own numbers while adding to the count of the other.
- **Can break your app:** raise an error when one mailer calls `pace_deliveries` twice. Before, only the last call counted.
- Wait at most about 5 seconds for a process that hangs while it has the database lock. With PostgreSQL, one such process could hold up all email.
- Count correctly in a PostgreSQL database whose default isolation level is higher than `READ COMMITTED`.
- Test with Redis Cluster, MariaDB and the `mysql2` gem.

## 0.1.0 (2026-12-17)

First version.

- Pace emails under one or more shared limits, such as 12 per second and 50,000 per day.
- Spread emails evenly or let them go in bursts, for each limit with `mode`, or by default with `spaced_up_to`.
- Keep part of a limit for urgent mail with `reserve` and `pace_priority`.
- Publish events, and show what is used with `ActionMailerPacer.usage`.
- Keep the count in Redis, or in PostgreSQL, MySQL or SQLite.
- Put delivery jobs back in the queue when the wait is long, each for its own time.
- Wait inside Active Job and native Sidekiq jobs, and only count outside jobs.
- Keep sending when the store fails.
