# frozen_string_literal: true

# A small Rails app for backends_test.rb, which runs this file in its own
# process: with the sidekiq command, or directly with "enqueue" or "solid_queue".

require "logger"
require "rails"
require "active_record/railtie"
require "active_job/railtie"
require "action_mailer/railtie"
ENV["BACKEND"] == "sidekiq" ? require("sidekiq") : require("solid_queue")
require "actionmailer_pacer"

class TestApp < Rails::Application
  config.root = ENV.fetch("APP_ROOT")
  config.eager_load = false
  config.logger = Logger.new($stderr)
  config.log_level = :warn
  config.active_job.queue_adapter = ENV.fetch("BACKEND").to_sym
  config.action_mailer.delivery_method = :smtp
  config.action_mailer.smtp_settings = { address: "127.0.0.1", port: ENV.fetch("SMTP_PORT").to_i, enable_starttls: false }

  if ENV["BACKEND"] == "sidekiq"
    require "redis-client"
    Sidekiq.configure_server { |c| c.average_scheduled_poll_interval = 1 }
    ActionMailerPacer.configure { |c| c.redis = RedisClient.config(url: ENV.fetch("REDIS_URL")).new_pool(size: 10) }
  else
    config.solid_queue.connects_to = { database: { writing: :queue } }
    ActionMailerPacer.configure { |c| c.database = :queue }
  end
end
Rails.application.initialize!

class AppMailer < ActionMailer::Base
  default from: "from@example.com"
  if ENV["RESCHEDULE"]
    pace_deliveries :ses, max_wait: 0.5, limits: [{ count: 20, per: 1.second },
                                                  { count: 10, per: 3.seconds, mode: :counted }]
  else
    pace_deliveries :ses, limits: [{ count: 20, per: 1.second }], max_wait: 30
  end
  def hello(to) = mail(to: to, subject: "Hi", body: "Hello")
end

if ENV["BACKEND"] == "sidekiq"
  class NativeJob
    include Sidekiq::Job

    def perform = 10.times { |i| AppMailer.hello("native#{i}@example.com").deliver_now }
  end
end

case ARGV.first
when "enqueue"
  if ENV["BACKEND"] == "solid_queue"
    ActiveRecord::Base.establish_connection(:queue)
    ActiveRecord::Migration.suppress_messages do
      load File.join(Gem.loaded_specs["solid_queue"].full_gem_path,
                     "lib/generators/solid_queue/install/templates/db/queue_schema.rb")
      load Dir[File.join(Rails.root, "db/*migrate/*.rb")].first
      CreateActionmailerPacerCounters.migrate(:up)
    end
    ActiveRecord::Base.establish_connection(:primary)
  end
  20.times { |i| AppMailer.hello("later#{i}@example.com").deliver_later(queue: :default) }
  NativeJob.perform_async if ENV["BACKEND"] == "sidekiq" && !ENV["RESCHEDULE"]
when "solid_queue"
  SolidQueue::Supervisor.start
end
