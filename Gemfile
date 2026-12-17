# frozen_string_literal: true

source "https://rubygems.org"

gemspec path: __dir__

# Set RAILS_VERSION, such as 7.1, to test against one Rails version.
rails_version = ENV["RAILS_VERSION"]
gem "actionmailer", *("~> #{rails_version}.0" if rails_version)
gem "activerecord", *("~> #{rails_version}.0" if rails_version)
gem "railties", *("~> #{rails_version}.0" if rails_version)

gem "connection_pool"
gem "minitest"
gem "rake"
gem "redis", ">= 5"
gem "redis-client"
gem "redis-clustering"

# Job backends, for test/backends_test.rb
gem "delayed_job", *("< 4.2" if rails_version == "7.1") # Newer ones need Rails 7.2.
gem "delayed_job_active_record"
gem "good_job"
gem "resque", *("< 3" if rails_version == "7.1") # Newer ones need Rails 7.2.
gem "resque-scheduler"
gem "sidekiq"
gem "solid_queue"

gem "mysql2" if ENV["TEST_DATABASE_URL"]&.start_with?("mysql2") # Needs MySQL's C library.
gem "pg"
gem "sqlite3"
gem "trilogy"

# Rails 8.0 and older pass an option that json 3 no longer accepts.
gem "json", "< 3" if rails_version && rails_version < "8.1"
