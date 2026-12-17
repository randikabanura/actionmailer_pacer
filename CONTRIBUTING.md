# Contributing

Bug reports and pull requests are welcome. For a larger change, please open an issue first.

[docs/spec.md](docs/spec.md) describes what the gem should do and why. If a change goes against it, change the spec in the same pull request.

## Running the tests

You need Ruby 3.2 or later and `redis-server`.

```bash
bundle install
```

```bash
bundle exec rake test
```

The tests start their own Redis on a free port and use a temporary SQLite file, so they do not touch your servers. They also start real workers of each supported job backend. The GoodJob tests need PostgreSQL, so they only run when `TEST_DATABASE_URL` points to one. The Redis Cluster tests need `redis-server` 7 or later. The whole run takes a few minutes.

| Variable | Use |
|---|---|
| `RAILS_VERSION` | Test against one Rails version, such as `7.1`. Delete `Gemfile.lock` and run `bundle install` with the same value first. |
| `TEST_DATABASE_URL` | Use PostgreSQL (`postgresql://...`) or MySQL or MariaDB (`trilogy://...`, or `mysql2://...` after another `bundle install` with the same value). The tests drop and create the table `actionmailer_pacer_counters` there, and on PostgreSQL also the schema `pacer_test_app`. |
| `TEST_REDIS_URL` | Use another Redis. The tests delete the keys that start with `actionmailer_pacer:` there. |

## Guidelines

- Write the failing test first.
- Test against real servers, not mocks.
- Both stores must behave the same. A change to `book.lua` needs the same change in `database_store.rb`, and `store_agreement_test.rb` checks that they agree.
- Never put email addresses or subjects in the store, events, errors or logs.
- Keep the runtime dependencies to `actionmailer` and `activejob`.
- Add a line to [CHANGELOG.md](CHANGELOG.md).

## Releasing

For maintainers:

1. Set the version in `lib/actionmailer_pacer/version.rb` and the date in `CHANGELOG.md`, and merge that to `master`.
2. On GitHub, open **Actions**, choose **Release** and run it on `master`. It runs all tests, publishes the gem and pushes the tag.

### Before the first release

1. On RubyGems, turn on two-factor login and add a pending trusted publisher: gem `actionmailer_pacer`, repository `randikabanura/actionmailer_pacer`, workflow `release.yml`, environment `release`.
2. On GitHub, create an environment named `release` in the repository settings. Add yourself as a required reviewer, so that nothing is published without your approval.
3. Run the workflow with the numeric ID of your RubyGems account as `owner`. Later releases leave it empty.
4. Add a second owner to the gem on RubyGems.
