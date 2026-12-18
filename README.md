# actionmailer_pacer

[![Gem Version](https://badge.fury.io/rb/actionmailer_pacer.svg)](https://badge.fury.io/rb/actionmailer_pacer)
[![CI](https://github.com/randikabanura/actionmailer_pacer/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/randikabanura/actionmailer_pacer/actions/workflows/ci.yml?query=branch%3Amaster)

Keeps Action Mailer under your email provider's sending limit. All processes of your app share one limit, and background jobs wait their turn instead of being refused by the provider.

It works with any Action Mailer delivery method, and with any Active Job backend that can schedule jobs. It is tested with Sidekiq, Solid Queue, GoodJob, Delayed Job, Resque (with resque-scheduler) and Rails' own `:async`. The shared count lives in Redis or in your SQL database.

This gem is not an official part of Rails.

## What it does

- Any number of limits at once, such as 12 emails per second and 50,000 per day.
- Short waits inside the job. For long waits, the job goes back in the queue.
- Room that only urgent mail can use.
- A pause for all processes when the provider still says "too fast", if you turn it on.
- An expiry for emails that are useless when late, such as login codes.
- Events and numbers for monitoring.

The design and its reasons are in [docs/spec.md](docs/spec.md).

## Setup

Requires Ruby 3.2 and Rails 7.1 or later.

```ruby
gem "actionmailer_pacer"
```

Then choose where to keep the count. This does not depend on which job backend you use.

### Redis

Redis 5 or later, with the `redis` or `redis-client` gem. (With Redis 5, `redis-client` needs `protocol: 2`.)

```ruby
# config/initializers/actionmailer_pacer.rb
ActionMailerPacer.configure do |config|
  config.redis = ConnectionPool.new(size: 10) { Redis.new(url: ENV["REDIS_URL"], timeout: 1) }
end
```

Redis Cluster works too, with the `redis-clustering` or `redis-cluster-client` gem.

Use a Redis that does not evict keys. Keep the timeout short, because each email waits for it while Redis is down.

### Database

PostgreSQL, MySQL, MariaDB or SQLite. Give the name of a database in `database.yml`, such as `:primary`, or `:queue` in an app with Solid Queue:

```ruby
# config/initializers/actionmailer_pacer.rb
ActionMailerPacer.configure do |config|
  config.database = :queue
end
```

```bash
bin/rails generate actionmailer_pacer:install --database=queue
```

```bash
bin/rails db:migrate
```

Leave out `--database` for the primary database.

The gem opens its own connections to this database, up to one per thread that sends email. If another process hangs while it has the gem's lock, other emails wait for at most about 5 seconds. PostgreSQL then takes the lock away from that process. With the other databases, the email follows `on_store_error`, described below. Set a `connect_timeout` in `database.yml`, so that a server that does not answer does not hold up email for long.

With SQLite, use a separate database file rather than the app's main one. SQLite allows one writer at a time, so an email sent inside an open transaction on the same file could not be counted. If you run Solid Queue on SQLite, use Rails 8 or later: with older versions, Solid Queue's own queries can fail with "database is locked".

## Use

```ruby
class ApplicationMailer < ActionMailer::Base
  pace_deliveries :ses, limits: [
    { count: 12, per: 1.second },
    { count: 50_000, per: 1.day }
  ]
end
```

An email goes when every limit has room. Mailers that use the same name share the limits, so give them the same list. The gem raises `ActionMailerPacer::ConfigurationError` when the lists differ, or when one mailer calls `pace_deliveries` twice. A mailer can replace the limits it inherits by using another name.

There are two kinds of limit:

- **Spaced**, the default up to 1 minute: emails are spread evenly. 12 per second means one every 83 ms.
- **Counted**, the default above 1 minute: emails go at any speed until the count is used up. This covers a rolling period, such as the last 24 hours, not a calendar day.

To choose yourself, add `mode: :spaced` or `mode: :counted` to a limit. To move the 1-minute boundary for all limits, use `spaced_up_to` in the initializer:

```ruby
ActionMailerPacer.configure do |config|
  config.spaced_up_to = 1.hour # 0 makes every limit counted.
end
```

A limit that changes from one kind to the other starts a new count, so do not switch a daily limit that is almost used up. Counted limits are kept in 288 blocks, which is 5 minutes for a day, so room can come back up to one block late.

**Set a per-second count about 15% below the real limit.** The gem controls when a send starts, but network delays vary, so emails can reach the provider closer together than they started. Keep your normal retries on as well.

| Option | Meaning |
|---|---|
| `limits` | The list of limits, or a lambda that returns it. A lambda is called again for each email. |
| `count_by` | `:recipient` (default) counts every to, cc and bcc address. `:message` counts emails. |
| `if` | A method name or lambda. Emails are only paced when it is true. |
| `max_wait` | Overrides the setting below. |
| `throttled_by` | Overrides the setting below, for apps with several providers. |
| `on_limit` | Overrides the setting below. |

### Urgent mail

Keep part of a counted limit for mail that must go out, such as password resets:

```ruby
class ApplicationMailer < ActionMailer::Base
  pace_deliveries :ses, limits: [
    { count: 12, per: 1.second },
    { count: 50_000, per: 1.day, reserve: 2_000 }
  ]
end

class PasswordMailer < ApplicationMailer
  pace_priority :high
end
```

Normal mail stops at 48,000. Mail with high priority can use all 50,000.

This does not move urgent mail to the front of the queue, because the gem only sees an email once its job starts. Send urgent mail through its own queue as well:

```ruby
class PasswordMailer < ApplicationMailer
  pace_priority :high
  self.deliver_later_queue_name = :urgent_mail
end
```

### Emails that expire

A login code that arrives an hour late is of no use. With `pace_expiry`, the gem drops an email that cannot go out in time:

```ruby
class LoginCodeMailer < ApplicationMailer
  pace_priority :high
  pace_expiry 10.minutes
end
```

- The time starts when you call `deliver_later`, or at the time you scheduled the email for. All time in the queue counts, also time that has nothing to do with the limits.
- The gem drops the email as soon as it knows that there will be no room in time. Otherwise it keeps trying until the time is over.
- The job then ends without an error. The gem writes a log line and publishes the `expired` event, so subscribe to it if you need to know.
- It only works for mailers with `pace_deliveries`, and only for `deliver_later`. With `deliver_now`, the gem does not know when the email was meant to go.
- Mailers that inherit from this one have the same expiry. `pace_expiry nil` turns it off.

### When the provider still says "too fast"

This can happen when another app uses the same account, for example. By default, the gem does nothing then: the error is raised, and your job's normal retries deal with it.

To let the gem handle it, set `throttled_by` to a lambda that recognizes the error and returns how long to pause. For Amazon SES over SMTP:

```ruby
ActionMailerPacer.configure do |config|
  config.throttled_by = lambda do |error|
    case error.message
    when /Maximum sending rate exceeded/ then 5.seconds
    when /Daily message quota exceeded/ then 10.minutes
    end
  end
end
```

When the lambda returns a time:

1. All mail under the same limit name pauses for that long, in every process. High-priority mail too.
2. The refused email goes back in the queue and uses up none of the job's retry attempts. After the pause, the waiting jobs come back one after another, not all at once.
3. If the job cannot go back in the queue, the provider's error is raised as usual. See the next section for when that is.

When it returns `nil`, it is another error and nothing changes. These conditions recognize "too fast" for other providers, according to the source or documentation of their gems:

| Provider | Condition |
|---|---|
| Amazon SES, API | `error.respond_to?(:code) && %w[TooManyRequestsException Throttling].include?(error.code)` |
| Postmark | `error.respond_to?(:status_code) && error.status_code.to_i == 429` |
| Mailgun | `error.respond_to?(:status) && error.status.to_i == 429` |
| Resend, Mailjet | `error.respond_to?(:code) && error.code.to_i == 429` |
| SendGrid | `error.message.include?("failed with 429")` |

```ruby
config.throttled_by = ->(error) { 5.seconds if error.respond_to?(:status_code) && error.status_code.to_i == 429 }
```

Good to know:

- Match only errors about your whole account. An error about one address, such as a full mailbox, would pause all mail.
- An email that the provider keeps refusing keeps going back in the queue. Watch the `throttled` event, or use `pace_expiry`.
- Emails that never wait still go during a pause, such as those sent outside a job. So do emails that already had their turn when the pause began.
- After the pause, mail goes at the full pace again. If the provider refuses often, lower your limit.
- Rails hides the error from the gem when `raise_delivery_errors` is off. SendGrid's gem has a setting with the same name, which is off by default.

## When there is no room

1. **Short wait**, up to `max_wait`: the job waits, then sends.
2. **Long wait:** a `deliver_later` job goes back in the queue for the time when there should be room. Each job gets its own time, so they do not all come back at once. This uses up none of the job's retry attempts.
3. **Too long for an email that expires:** the email is dropped, see above.
4. **The job cannot go back in the queue:** the gem follows `on_limit`, described below. This happens when running the job again would repeat something: your own job that calls `deliver_now`, or a mailer method that has already sent an email. It also happens when the queue cannot schedule jobs, as with the `:inline` adapter.

A job that goes back in the queue runs its mailer method again later. If that method does more than build the email, such as updating a record, that happens again too.

## Settings

| Setting | Default | Meaning |
|---|---|---|
| `max_wait` | `5` | The longest time, in seconds, that a job waits. |
| `spaced_up_to` | `60` | The longest time frame, in seconds, that is spaced when a limit has no `mode`. Longer ones are counted. |
| `on_limit` | `:auto` | What to do when the wait would be longer and the job cannot go back in the queue. See below. |
| `on_store_error` | `:send` | When Redis or the database fails, send without pacing and report the error to `Rails.error`. `:raise` raises `ActionMailerPacer::StoreError` instead. |
| `throttled_by` | none | A lambda that recognizes the provider's "too fast" errors and returns how long to pause. See above. |
| `outside_jobs` | `:count` | Outside a background job, such as in a web request, count the email but do not wait. `:wait` waits there too. |

`on_limit` can be:

- `:auto`: send anyway if this job has already sent an email, otherwise raise `ActionMailerPacer::LimitReached`. If it always raised, your job backend would retry the job and send the earlier emails twice.
- `:raise`: always raise. The error has `retry_in` and `retry_at`.
- `:send`: always send anyway, and count the email.

An email with more recipients than a counted limit allows can never fit. It raises `ActionMailerPacer::EmailTooLarge` wherever `LimitReached` would be raised.

## Monitoring

`ActionMailerPacer.usage(:ses)` returns one entry per limit:

```ruby
day = ActionMailerPacer.usage(:ses).last
day.used                   # => 41250
day.left                   # => 6750, for normal mail
day.left_for_high_priority # => 8750
```

Each entry also has `mode`, `count`, `per` (in seconds) and `reserve`. For a spaced limit, `used` is the number of emails booked ahead. A mailer that uses the name must be loaded, which is always the case when your app loads all its code at start, as in production.

The gem also publishes `ActiveSupport::Notifications` events:

| Event | When | Extra payload |
|---|---|---|
| `wait.actionmailer_pacer` | A job waited for its turn | `wait` |
| `reschedule.actionmailer_pacer` | A job went back in the queue | `wait`, `job_id` |
| `limit_reached.actionmailer_pacer` | There was no room and the job could not go back in the queue | `wait` (`nil` if the email can never fit), `sent` |
| `throttled.actionmailer_pacer` | The provider refused an email as too fast, and the limit is paused | `wait`, the length of the pause |
| `expired.actionmailer_pacer` | An email was dropped because of `pace_expiry` | `age`, `wait` (`nil` if it was already too late), `job_id` |
| `store_error.actionmailer_pacer` | Redis or the database failed | `error`, `sent` |

Every payload has `limit`, `mailer` and `priority`. `wait` and `age` are in seconds, and `sent` says whether the email went out anyway.

```ruby
ActiveSupport::Notifications.subscribe("reschedule.actionmailer_pacer") do |event|
  StatsD.increment("mail.rescheduled", tags: ["limit:#{event.payload[:limit]}"])
end
```

## Good to know

- **A custom `delivery_job`** goes back in the queue as a whole. If it does more than deliver, that work is repeated.
- **New emails can overtake.** Places in line are planned, not booked, so under constant overload an email can be put back more than once.
- **After deleting queued emails**, their planned places remain for a while, so other postponed jobs can come back later than needed. This is at most one time frame of your longest counted limit. Emails that find room are not affected.
- **Waiting holds a worker thread.** Give email its own queue and threads, so other jobs are not held up.
- **Jobs outside Active Job:** native Sidekiq jobs are recognized. For others, such as native Resque jobs, wrap the work in `ActionMailerPacer.in_job { ... }`.
- **Nothing is counted** when `perform_deliveries` is off or the delivery method is `:test`.
- **Failed sends still count**, so the gem can be a little too strict but not too loose.
- **Interceptors run after counting.** If one changes the recipients, the count can be wrong.
- **Changing a limit:** a new `count` keeps what was already counted. A new `per` starts again from zero.
- **Other apps** on the same provider account use the same limit. Share one store between them, or split the limit.
- **Privacy:** the gem stores counts only. It never puts email addresses or subjects in the store, its events, its errors or its log lines.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). To report a security problem, see [SECURITY.md](SECURITY.md).

## License

The gem is available as open source under the terms of the [MIT License](LICENSE).
