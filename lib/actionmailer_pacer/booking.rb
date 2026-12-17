# frozen_string_literal: true

module ActionMailerPacer
  # A store's answer. When booked, +wait+ is the number of seconds until the
  # email may go. Otherwise nothing was booked, and it is how long it would take.
  #
  # +place+ is the number of seconds after which a refused job should come back,
  # if it asked to join the line.
  Booking = Data.define(:booked, :wait, :place) do
    alias_method :booked?, :booked

    # Takes the times in microseconds.
    def self.from_us(booked:, wait:, place: nil)
      new(booked: booked, wait: wait / 1_000_000.0, place: place && place / 1_000_000.0)
    end
  end
end
