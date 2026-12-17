# frozen_string_literal: true

# A small Rails app for backends_test.rb, which runs this file in its own
# processes: "enqueue" to add the jobs, then one or more workers.
#
# BACKEND is the job backend, STORE is where the gem keeps its counts.

require "logger"
require "rails"
require "active_record/railtie"
require "active_job/railtie"
require "action_mailer/railtie"

BACKEND = ENV.fetch("BACKEND")
RESCHEDULE = ENV.key?("RESCHEDULE")

case BACKEND
when "resque"
  require "resque"
  require "resque-scheduler"
  require "resque/scheduler"
when "delayed_job"
  require "delayed_job_active_record"
when "async"
  nil # Part of Rails.
else
  require BACKEND
end
require "redis-client"
require "actionmailer_pacer"

class TestApp < Rails::Application
  config.root = ENV.fetch("APP_ROOT")
  # Resque runs each job in a new process. Without this, each would load Rails again.
  config.eager_load = BACKEND == "resque"
  config.logger = Logger.new($stderr)
  config.log_level = :warn
  config.active_job.queue_adapter = BACKEND.to_sym
  config.action_mailer.delivery_method = :smtp
  config.action_mailer.smtp_settings = { address: "127.0.0.1", port: ENV.fetch("SMTP_PORT").to_i, enable_starttls: false }

  ActionMailerPacer.configure do |pacer|
    case ENV.fetch("STORE")
    when "redis" then pacer.redis = RedisClient.config(url: ENV.fetch("REDIS_URL"), protocol: 2).new_pool(size: 10)
    when "queue_database" then pacer.database = :queue
    when "database" then pacer.database = :primary
    end
  end

  case BACKEND
  when "sidekiq" then Sidekiq.configure_server { |sidekiq| sidekiq.average_scheduled_poll_interval = 1 }
  when "solid_queue" then config.solid_queue.connects_to = { database: { writing: :queue } }
  when "resque"
    Resque.redis = Redis::Namespace.new("pacer_test_resque", redis: Redis.new(url: ENV.fetch("REDIS_URL")))
    Resque::Scheduler.poll_sleep_amount = 0.5
  when "delayed_job" then Delayed::Worker.sleep_delay = 0.2
  end
end
Rails.application.initialize!

class AppMailer < ActionMailer::Base
  default from: "from@example.com"
  if RESCHEDULE
    pace_deliveries :ses, max_wait: 0.5, limits: [{ count: 20, per: 1.second },
                                                  { count: 10, per: 3.seconds, mode: :counted }]
  else
    pace_deliveries :ses, limits: [{ count: 20, per: 1.second }], max_wait: 30
  end
  def hello(to) = mail(to: to, subject: "Hi", body: "Hello")
end

def send_natively = 10.times { |i| AppMailer.hello("native#{i}@example.com").deliver_now }

# Jobs that do not go through Active Job. The gem recognizes those of Sidekiq.
case BACKEND
when "sidekiq"
  class NativeJob
    include Sidekiq::Job
    def perform = send_natively
  end
when "resque"
  class NativeJob
    def self.perform = ActionMailerPacer.in_job { send_natively }
  end
end

def prepare_database
  case BACKEND
  when "solid_queue"
    ActiveRecord::Base.establish_connection(:queue)
    load File.join(Gem.loaded_specs["solid_queue"].full_gem_path,
                   "lib/generators/solid_queue/install/templates/db/queue_schema.rb")
  when "delayed_job"
    Rails::Generators.invoke("delayed_job:active_record", ["--quiet"], destination_root: Rails.root.to_s)
  when "good_job"
    Rails::Generators.invoke("good_job:install", ["--quiet"], destination_root: Rails.root.to_s)
  else
    return
  end
  Dir[Rails.root.join("db/*migrate/*.rb")].sort.each do |file|
    require file
    File.basename(file, ".rb").sub(/\A\d+_/, "").camelize.constantize.migrate(:up)
  end
  ActiveRecord::Base.establish_connection(:primary)
end

def enqueue
  20.times { |i| AppMailer.hello("later#{i}@example.com").deliver_later(queue: :default) }
  return if RESCHEDULE

  case BACKEND
  when "sidekiq" then NativeJob.perform_async
  when "resque" then Resque.enqueue_to(:default, NativeJob)
  end
end

case ARGV.first
when "enqueue"
  require "rails/generators"
  ActiveRecord::Migration.suppress_messages { prepare_database }
  enqueue
when "solid_queue" then SolidQueue::Supervisor.start
when "delayed_job" then Delayed::Worker.new.start
when "resque" then Resque::Worker.new("default").work(0.1)
when "resque_scheduler" then Resque::Scheduler.run
when "async"
  # Has no process of its own: jobs run in the process that adds them.
  trap(:TERM) { exit!(0) }
  enqueue
  sleep
end
