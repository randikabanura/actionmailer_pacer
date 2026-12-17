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
gem "sidekiq"
gem "solid_queue"

gem "pg"
gem "sqlite3"
gem "trilogy"

# Rails 8.0 and older pass an option that json 3 no longer accepts.
gem "json", "< 3" if rails_version && rails_version < "8.1"
