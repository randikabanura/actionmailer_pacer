# frozen_string_literal: true

module ActionMailerPacer
  # How much of one limit is used, from ActionMailerPacer.usage.
  #
  # For a counted limit, +used+ is the number of emails in its time frame. For a
  # spaced limit, it is the number booked ahead.
  Usage = Data.define(:mode, :count, :per, :reserve, :used) do
    # Room for normal mail.
    def left = [count - reserve - used, 0].max

    # Room for mail with high priority, which can also use the reserve.
    def left_for_high_priority = [count - used, 0].max
  end
end
