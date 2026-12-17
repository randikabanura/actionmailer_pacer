# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"

# Boots a Rails app in its own process, as in development.
class ReloadTest < PacerTest
  APP = <<~RUBY
    require "rails"
    require "action_mailer/railtie"
    require "active_job/railtie"
    require "actionmailer_pacer"

    class ReloadApp < Rails::Application
      config.load_defaults Rails::VERSION::STRING.to_f
      config.root = __dir__
      config.eager_load = false
      config.enable_reloading = true
      config.logger = Logger.new(nil)
    end

    def write(name, count)
      File.write("\#{__dir__}/app/mailers/\#{name.underscore}.rb",
                 "class \#{name} < ActionMailer::Base\\n  pace_deliveries :ses, limits: [{ count: \#{count}, per: 1 }]\\nend\\n")
    end

    def load_both
      [FirstMailer, SecondMailer].map { |mailer| mailer._delivery_pacing.limits.first.count }
    end

    write "FirstMailer", 10
    write "SecondMailer", 10
    Rails.application.initialize!
    p load_both

    write "FirstMailer", 12
    write "SecondMailer", 12
    Rails.application.reloader.reload!
    p load_both

    write "SecondMailer", 13
    Rails.application.reloader.reload!
    begin
      load_both
    rescue ActionMailerPacer::ConfigurationError => e
      puts e.message
    end
  RUBY

  def test_limits_can_change_when_the_code_is_reloaded
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p("#{root}/app/mailers")
      File.write("#{root}/app.rb", APP)
      env = { "RUBYLIB" => File.expand_path("../lib", __dir__) }
      output, errors, status = Open3.capture3(env, RbConfig.ruby, "#{root}/app.rb")
      assert_predicate status, :success?, errors
      first, second, third = output.lines(chomp: true)
      assert_equal ["[10, 10]", "[12, 12]"], [first, second]
      assert_match(/SecondMailer and FirstMailer both use pace_deliveries "ses"/, third)
    end
  end
end
