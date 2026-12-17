# actionmailer_pacer: gem specification

Status: 0.1.0 was released on 2026-12-17. Section 11 lists what 1.0.0 adds. First draft 2026-12-17, revised the same day after checking it against the Rails 7.1 and 8.1 source. Section 10 lists what the revision changed.

`actionmailer_pacer` keeps an Action Mailer app under its email provider's sending limits. You give it one or more limits, such as 14 per second and 50,000 per day, and every process in the app shares them through Redis or the app's database.

## 1. The problem

Email providers limit how fast and how much you can send. Amazon SES, for example, has a per-second limit and a 24-hour limit, and refuses anything above them. An app with several background workers can pass the per-second limit easily, because no single worker knows what the others are sending.

Retrying refused emails works, but they arrive late, fill the error log, and can be refused again.

## 2. Scope

**In the first version**

- Any number of limits at the same time, each with a count and a time frame.
- Limits shared by all processes and machines through Redis or a SQL database (PostgreSQL, MySQL, MariaDB or SQLite).
- Short waits inside the job, and rescheduling for long waits.
- Works with any Action Mailer delivery method (SMTP or API) and any Active Job backend that supports scheduled jobs.

**Not in the first version**

- Sending several emails in one API call.
- Separate limits for each receiving domain, such as Gmail.
- Reading the limits from the provider's API.
- A web dashboard.

## 3. How it is used

This is the full interface. The README says which parts exist today.

```ruby
# config/initializers/actionmailer_pacer.rb
ActionMailerPacer.configure do |config|
  config.redis = ConnectionPool.new(size: 10) { Redis.new(url: ENV["REDIS_URL"]) }
end
```

An app without Redis, for example one that runs Solid Queue, uses its database instead. The value is a name from `database.yml`:

```ruby
ActionMailerPacer.configure do |config|
  config.database = :queue
end
```

```ruby
class ApplicationMailer < ActionMailer::Base
  pace_deliveries :ses,
                  limits: [
                    { count: 12, per: 1.second },
                    { count: 50_000, per: 1.day, reserve: 2_000 }
                  ],
                  if: :sending_through_ses?
end

class PasswordMailer < ApplicationMailer
  pace_priority :high
  pace_expiry 10.minutes
end
```

- `:ses` names the shared limit. Two mailers that use the same name share it.
- `reserve` keeps part of a counted limit for high-priority mail. Normal mail stops at the count minus the reserve, whoever used the rest.
- `limits` also accepts a lambda, so the numbers can come from environment variables. It is called once when the class loads, to check the settings, and again for each email.

## 4. Requirements

### Limits

- **R1.** Accept one or more limits. An email is sent only when every limit has room.
- **R2.** Check and book all limits in one atomic step. If one limit has no room, nothing is booked on the others.
- **R3.** Count recipients (to, cc and bcc), not messages. Allow `count_by: :message` for providers that count messages. Skip mailer methods that never call `mail`: Rails still runs the delivery callbacks for them, with a placeholder message.
- **R4.** Support two ways of limiting:
  - **Spaced:** emails are spread evenly. 12 per second means one every 83 ms. Default for time frames up to 1 minute.
  - **Counted:** emails go at any speed until the count is used up. Default for longer time frames.

  `mode: :spaced` or `mode: :counted` overrides the default for one limit. `config.spaced_up_to` moves the 1-minute boundary for all limits.
- **R5.** Counted limits cover a rolling period, such as the last 24 hours, not a calendar day.
- **R6.** Use the clock of the Redis or database server, never the clock of the app server.

### When there is no room

- **R7.** If the wait is at most `max_wait` (default 5 seconds), wait inside the job.
- **R8.** If the wait is longer, put the job back in the queue for the time when there should be room. This must not use up one of the job's retry attempts.
- **R9.** Reschedule only when it is safe: the job is an Action Mailer delivery job, and it has not sent any email yet in this run. See issue 1.
- **R10.** When rescheduling is not safe, follow `on_limit`:
  - `:auto` (default) sends if this run has already sent an email, and raises otherwise.
  - `:raise` always raises `ActionMailerPacer::LimitReached` with the time to try again.
  - `:send` always sends anyway and counts the email.
- **R11.** Give each rescheduled job its own place in line, so they do not all start at the same time. The store works out the place, see issue 13.

- **R22.** With `pace_expiry`, drop an email from `deliver_later` that cannot go out in time, and publish an event. The time starts when the email was first meant to go and includes all time in the queue. See issue 14.

- **R23.** When the provider refuses an email and `throttled_by` recognizes the error, pause all mail of that name in all processes for the time it returns. Put the job back in the queue under the conditions of R9, without using a retry attempt. Otherwise raise the provider's error. Not set by default. See issue 15.

### Where the email is sent from

- **R12.** Outside a background job, for example in a web request, count the email but never wait. Make this configurable. Native Sidekiq jobs, which do not go through Active Job, count as background jobs: they can wait but not be rescheduled.
- **R13.** Do nothing when `perform_deliveries` is off, when the delivery method is `:test`, or when the `if:` condition is false.

### Failures

- **R14.** If the store is unreachable, send without waiting and report the error. Allow `on_store_error: :raise`.
- **R15.** Reject bad settings when the app starts: a zero or negative count, a missing time frame, a reserve as large as the limit, or a reserve on a spaced limit, or two limits with the same mode and time frame. Setting both `redis` and `database` is also an error. So are two mailers that use one name with different limits, and two `pace_deliveries` in one mailer. Limits from a lambda are not compared, because they can change at any time.

### Visibility

- **R16.** Publish `ActiveSupport::Notifications` events: `wait`, `reschedule`, `limit_reached`, `expired`, `throttled` and `store_error`, each followed by `.actionmailer_pacer`.
- **R17.** `ActionMailerPacer.usage(:ses)` returns what is used and what is left for each limit. It takes the limits from the mailer that last declared the name, so a mailer that uses it must be loaded. For a spaced limit, "used" is how many emails are booked ahead.
- **R18.** Never put email addresses or subjects in the store, events or logs.

### Support

- **R19.** Ruby 3.2 and later, Rails 7.1 and later. Rails 7.1 added the `before_deliver` callback the gem depends on.
- **R20.** Two stores with the same behavior. The app picks one:
  - **Redis** 5 and later, with `redis` or `redis-client`, and Redis Cluster.
  - **Database:** PostgreSQL, MySQL, MariaDB or SQLite through Active Record. An install generator adds the table.
- **R21.** Work with Sidekiq (through Active Job and as native jobs) and Solid Queue, and test against both. Also test against GoodJob, Delayed Job, Resque with resque-scheduler, and Rails' `:async`. Depend on none of them. The store and the job backend are independent choices.

## 5. Issues to address

### Issue 1: rescheduling can send duplicates

Rescheduling runs the whole job again. That is only safe if nothing has happened yet. Two common cases break it:

- A job that does other work and then calls `deliver_now`. Running it again repeats the other work.
- A mailer method that sends several emails itself, one `deliver_now` per person. If the limit is reached at the fifth person, the first four get the email twice.

Raising an error has the same problem as rescheduling, because the job backend then retries the job. In a test with five people and room for three, a retry after `LimitReached` sent the first three emails twice.

**Answer:** R9 and R10. Keep a per-job record of whether an email has gone out, and clear it when the job ends. The record covers every mailer in the job, not only paced ones. Once an email has gone out, going slightly over the limit is better than sending duplicates.

Rescheduling also runs the mailer method again, because Rails runs it before the delivery callbacks. Any side effects in it repeat. Document this.

### Issue 2: Rails can swallow the signal to reschedule

Rails passes errors raised in `before_deliver` to the mailer's own `rescue_from` handlers, then to a catch-all handler in `ActionMailer::MailDeliveryJob`. A mailer with `rescue_from StandardError` would hide the gem's signal, and the email would be lost.

**Answer:** use `throw`, not an exception, and catch it around the job's `perform_now`. No `rescue` can intercept it. A trial on Rails 8.1 rescheduled correctly with a mailer that rescues everything and with a custom `delivery_job`. The job goes back in the queue only after the `throw` has left the job's code. Otherwise a rollback of a transaction around the job could delete it again. If the queue cannot accept the rescheduled job, follow `on_limit`.

### Issue 3: a large email may never fit

With 14 per second, an email to 20 people is larger than the whole limit and would wait forever.

**Answer:** for spaced limits, let it through and make the next email wait longer. For counted limits, raise `ActionMailerPacer::EmailTooLarge` where `LimitReached` would be raised, because it can never fit. For normal mail, "fit" means the count minus the reserve.

### Issue 4: evenly spaced sends do not arrive evenly

The gem controls when a send starts. Network delay varies, so two emails can still reach the provider closer together than planned.

**Answer:** tell users to set the count about 15% below the real limit. In a local test against a fake server with a limit of 14, a rate of 13 gave 21 refusals out of 400, and 12 gave 1 or 2. Keep normal retries on as well.

### Issue 5: waiting holds a worker thread

While jobs wait, they block threads that other queues may need.

**Answer:** keep `max_wait` low and recommend separate threads for mail. Recommend not sending inside an open database transaction.

### Issue 6: urgent email stuck behind a mailing

A password reset can wait behind thousands of newsletters, or find the daily limit used up.

**Answer:** `reserve` solves the daily limit. It does not solve the order of the queue, because the gem only sees an email once its job starts. The README should recommend a separate queue for urgent mail.

### Issue 7: storing a rolling count

One Redis entry per email is exact, but 50,000 entries per limit is wasteful.

**Answer:** count in blocks of 1/288 of the time frame. For a day that is 5 minutes. A block counts in full until all of it has expired, so the gem can be up to one block too strict but never too loose. An email that waits is counted in the block in which it will be sent, not the one in which it was booked.

### Issue 8: failed and refused sends

A booked slot is used even if the send then fails, or if a later `before_deliver` callback stops it.

**Answer:** do not give slots back in the first version. The count is then a little too high, which is the safe direction. Check how each provider counts refused messages.

### Issue 9: emails the gem cannot see

Other apps on the same provider account, or environments with their own Redis, use up the same limit.

**Answer:** document it. Users can share one Redis or split the limit between apps. `deliver_now!` ignores `perform_deliveries`, so with deliveries turned off it sends without being counted.

### Issue 10: interceptors run later

Action Mailer interceptors run after `before_deliver` and can change the recipients, so the count can be wrong when an app uses one to redirect mail.

**Answer:** accept and document it. Hooking into the delivery method would see the final recipients, but Rails hides errors raised there when `raise_delivery_errors` is off, which would break rescheduling.

### Issue 11: Redis Cluster

A script that uses several keys fails on a cluster if the keys are on different servers.

**Answer:** put the limit's name in a hash tag, such as `actionmailer_pacer:{ses}:day`.

### Issue 12: database locks and open transactions

The database store locks one row per limit name while it books. One lock covers all limits of that name, so two senders cannot deadlock. MySQL is the exception: there, all names share one lock row (see below). If it used the app's own connection inside an open transaction, the lock would last until that transaction ends and hold up every other sender. A rollback would also undo the booking.

**Answer:** use a separate connection pool, even when the table is in the app's main database. Never hold the lock while waiting. This costs up to one extra connection per sending thread.

SQLite allows one writer at a time, so sending inside an open write transaction on the same file cannot book a slot and falls under R14. Recommend a separate database file, as Solid Queue does by default.

If the database reports a deadlock or a busy file, try once more. Nothing was booked, so this is safe. Before Rails 8, the first write on a new SQLite connection can fail this way at once; without the second try, the first emails after a start went out unpaced.

Two more findings from the first CI run:

- **MySQL, deadlocks:** a query can also lock rows and gaps next to the ones it needs, for example next to a row that was just deleted. So on MySQL all names share one lock row, which every sender takes first. Its key sorts before all others, so no row is ever added in the gap before it. Bookings for different names wait for each other there, but only for the few queries of a booking.
- **MySQL, stale counts:** by default, a transaction keeps seeing the data as it was at its first read. In the first booking of a process, Rails reads the table's structure before the gem has the lock, so the counts could be from before other bookings: 113 emails went out where the limit was 100. The gem's transactions therefore use `READ COMMITTED`.
- **SQLite before Rails 8:** a thread that waits for the lock stops all other threads, also the one that has the lock. The gem sets its own wait on its connections, which lets them run. Solid Queue has the same problem on its own connections, so its tests with SQLite need Rails 8.

A process can also hang while it has the lock, for example when its machine is paused. In a test on PostgreSQL, the other senders waited for as long as it hung. So the gem waits at most 5 seconds for the lock, and then R14 applies. PostgreSQL also ends a transaction of the gem that does nothing for 4 seconds. This frees the lock just before the others give up, so their emails are still paced. On SQLite, the app's own timeout applies, twice because of the second try.

### Issue 13: how to hand out places in line

When a daily limit is used up, thousands of jobs are refused within minutes. If all are told the same time, they all come back at once, most are refused again, and this repeats.

**Answer:** the store keeps a second, planned count next to each real one. A refused job gets the first time at which the real and planned emails together leave room, and is then added to the plan.

- **The plan is never a booking.** A returning job books like any other. If places were booked, deleting a queued mailing would leave its slots blocking all other mail. It would also leave no room for urgent mail.
- **High-priority mail has its own line.** Otherwise an urgent email that finds even the reserve used up would be planned behind every postponed newsletter.
- **A place is at most one time frame away**, the longest one, when there is a counted limit. Jobs further back return then and get a new place. This also limits the delay after queued jobs are deleted, because the plan still holds their places for a while.
- **Emails can be overtaken.** New emails can take room before a returning job does. That job then gets a new place.

### Issue 14: when to drop an email that expires

Active Job sets a job's times again whenever the job goes back in the queue, so its age would start from zero each time.

**Answer:** keep the first time in the job's own data, only for mailers with an expiry.

Dropping an email is final, so the gem only does it when it is certain. Booked room never comes back, so an email is dropped at once when the wait is longer than the time it has left. The place in line is not certain, because the plan can contain jobs that were deleted. So when only the place is too late, the job does not join the line, and comes back at a random time before it expires. Each time there is less time left, so this ends after a few tries.

A dropped email does not count as sent (R9), and the job ends without an error, because a retry could not help.

### Issue 15: the provider still says "too fast"

There is no standard error for this, and a similar error can be about one address, such as a full mailbox. A wrong guess would pause all mail.

**Answer:** the gem does not guess. The app's lambda recognizes the error and gives the length of the pause. There is no hidden default.

- **In the store,** a pause is a time until which no limit of the name has room. The rest of the arithmetic stays the same, so waiting, places in line and `on_limit` work as usual. A second refusal can make a pause longer, never shorter, so ten refusals at once count as about one.
- **The error must come from the delivery method.** An `after_deliver` callback can raise a similar error from another service, when the email is already out. Putting the job back would then send it twice.
- **A refused email does not count as sent** (R9), because the provider did not accept it.
- **If the store fails,** the job still goes back in the queue, only without a pause for the others.

## 6. Build plan

1. **Spaced limits.** Both stores, settings, `before_deliver` hook, waiting, recipient count, store failure, `on_limit`. One spaced limit per name. (R3, R6, R7, R10, R12 to R15, R20, R21)
2. **Several limits.** Counted limits, rolling period, one atomic booking. (R1, R2, R4, R5)
3. **Rescheduling.** The riskiest part; issues 1 and 2 belong here. (R8, R9, R11)
4. **Priority and visibility.** Reserve, events, `usage`. (R16 to R18)
5. **Release polish.** README, changelog, CI for each supported Ruby and Rails version, trusted publishing.

0.1.0 was planned for after step 1, to claim the name with something that works. All steps were finished before a release, so 0.1.0 contains them all.

Each step ends with passing tests and something usable.

### Instructions for whoever builds it

- Write the failing test first.
- Test against a real Redis and real databases, not mocks. Run the same store tests against every store.
- Put the limit arithmetic in the store (a script for Redis, Ruby under a row lock for the database) and the decision to wait, reschedule or raise outside it.
- Keep runtime dependencies to `actionmailer` and `activejob`. The app brings its own Redis client or Active Record, so the gem depends on neither.
- If a requirement here turns out to be wrong, change this file first.

## 7. Done when

- Several processes sending 400 emails at once through a fake server never start more than the set rate.
- With limits of 12 per second and 100 per day, 150 emails give exactly 100 sent and 50 rescheduled.
- A reached daily limit books nothing on the per-second limit.
- A mailer method that sends to five people, with room for three, sends all five, each once.
- A mailer with `rescue_from StandardError` still reschedules and loses no email.
- Stopping the store halfway through a run loses no email.
- All of this holds for both stores. Waiting and rescheduling work with the real workers of every backend in R21.
- With normal mail at the limit, high-priority mail can still use the reserve.
- The tests pass on every supported Rails version.

## 8. Name and similar gems

**`actionmailer_pacer`** is the chosen name. It says which library it extends and what it does.

- The module is `ActionMailerPacer`, written like Rails' own `ActionMailer`.
- The main file is `lib/actionmailer_pacer.rb`. The gem uses plain `require_relative`, not Zeitwerk, so it needs no inflection.
- The README should say that the gem is not an official part of Rails.

Also considered: `mail_pacer`, `mail_quota` (fits the daily limit but not the waiting), `mail_governor` and `mailer_throttle`.

None of these five names was taken on RubyGems on 2026-12-17. A name is only reserved once a version is published.

| Gem | What it does | Why it is not enough |
|---|---|---|
| `ar_mailer_aws` | Sends through SES with a per-second and a daily limit | Keeps mail in a database table and needs its own sending process; SES only |
| `sidekiq-throttled` | Limits how often Sidekiq jobs run | Sidekiq only; works on jobs, so it does not see recipients or a `deliver_now` inside other work |
| `ruby-limiter` | Limits how often a method runs | As far as we know, works inside one process only; confirm before relying on this |

This was a short search on RubyGems by name and keyword, not a full review.

### To decide

1. Which RubyGems account owns the gem, and who is the second owner? The repository is `randikabanura/actionmailer_pacer`.

## 9. Publishing as a public gem

Decided on 2026-12-17: the gem will be public.

- **License:** MIT, as in the LICENSE file.
- **Any provider.** Use SES only as an example in the README. No provider's address or limits belong in the code.
- **Repository files:** README, LICENSE, CHANGELOG, CONTRIBUTING, and SECURITY with a private way to report problems.
- **Versions:** follow semantic versioning. From 1.0.0, a change that breaks apps needs a new major version.
- **Releases:** require two-factor login on RubyGems (`rubygems_mfa_required`) and publish from CI with trusted publishing, so no API key is stored.
- **Two owners.** Add a second RubyGems owner, so releases don't depend on one person.
- **Claim the name** with a first working version, not an empty placeholder.

## 10. What the 2026-12-17 revision changed

| Where | Change |
|---|---|
| R3 | Skip the placeholder message Rails uses when a mailer method never calls `mail` |
| R4 | `spaced_up_to` makes the default kind of limit configurable |
| R10, issue 1 | New default `:auto`; raising after a send causes duplicates on retry |
| R11 | A place in line for each job instead of random spreading |
| R12 | Native Sidekiq jobs count as background jobs |
| R15 | `reserve` only on counted limits |
| Issue 2 | `throw` instead of an exception plus a record on the job |
| Issue 7 | Block size follows the time frame |
| Build plan | `on_limit` moves to step 1 |
| R14, R20, R21, issue 12 | A database store next to Redis, and tests with real workers of six job backends; `on_redis_error` becomes `on_store_error` |
| Dependencies | No Redis client dependency; the app passes one in |

## 11. What 1.0.0 adds

| Where | Change |
|---|---|
| R22, issue 14 | `pace_expiry` drops emails that cannot go out in time |
| R23, issue 15 | `throttled_by` pauses a limit when the provider says "too fast" |
| R15 | Conflicting or repeated `pace_deliveries` raise an error |
| Issue 12 | A limit on how long one process can keep the database lock |
| R20 | Tests with Redis Cluster, MariaDB and `mysql2` |
