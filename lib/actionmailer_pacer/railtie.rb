# frozen_string_literal: true

require "rails/railtie"

module ActionMailerPacer
  class Railtie < Rails::Railtie
    generators { require "generators/actionmailer_pacer/install/install_generator" }

    initializer "actionmailer_pacer.sidekiq" do
      if defined?(::Sidekiq)
        ::Sidekiq.configure_server do |config|
          config.server_middleware { |chain| chain.add JobRun::SidekiqMiddleware }
        end
      end
    end

    initializer "actionmailer_pacer.reloading" do |app|
      app.reloader.before_class_unload { ActionMailerPacer.forget_declared_limits }
    end

    config.after_initialize { ActionMailerPacer.config.check_store!(Rails.env) }
  end
end
