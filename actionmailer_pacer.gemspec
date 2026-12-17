# frozen_string_literal: true

require_relative "lib/actionmailer_pacer/version"

Gem::Specification.new do |spec|
  spec.name = "actionmailer_pacer"
  spec.version = ActionMailerPacer::VERSION
  spec.authors = ["Banura Randika Perera"]
  spec.summary = "Keeps Action Mailer under your email provider's sending limits."
  spec.description = "Shares email sending limits, such as 12 per second and 50,000 per day, between all " \
                     "processes of a Rails app through Redis or the database. Background jobs wait their " \
                     "turn or go back in the queue instead of being refused by the provider. Works with " \
                     "Sidekiq, Solid Queue and other Active Job backends."
  spec.homepage = "https://github.com/randikabanura/actionmailer_pacer"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2"

  spec.metadata = {
    "source_code_uri" => spec.homepage,
    "changelog_uri" => "#{spec.homepage}/blob/master/CHANGELOG.md",
    "bug_tracker_uri" => "#{spec.homepage}/issues",
    "rubygems_mfa_required" => "true"
  }

  spec.files = Dir["lib/**/*.{rb,lua,tt}", "README.md", "CHANGELOG.md", "LICENSE"]

  spec.add_dependency "actionmailer", ">= 7.1"
  spec.add_dependency "activejob", ">= 7.1"
end
