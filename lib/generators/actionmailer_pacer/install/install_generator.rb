# frozen_string_literal: true

require "rails/generators"
require "rails/generators/active_record"

module ActionMailerPacer
  module Generators
    # bin/rails generate actionmailer_pacer:install --database=queue
    class InstallGenerator < Rails::Generators::Base
      include ActiveRecord::Generators::Migration

      namespace "actionmailer_pacer:install"
      source_root File.expand_path("templates", __dir__)
      desc "Adds the table for the database store. Not needed with Redis."
      class_option :database, type: :string, aliases: "--db",
                              desc: "The database for the table, as named in database.yml"

      def create_migration_file
        migration_template "create_counters.rb.tt",
                           File.join(db_migrate_path, "create_actionmailer_pacer_counters.rb")
      end

      private

      def migration_version = "[#{ActiveRecord::VERSION::STRING.to_f}]"
    end
  end
end
