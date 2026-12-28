module BillingHelper
  def billing_date(time) = time.strftime("%-d %B %Y")

  # Where an organization stands, in one line.
  def billing_summary(standing)
    ends = standing.ends_at && billing_date(standing.ends_at)
    case standing.state
    when :exempt then "None needed"
    when :complimentary then "#{standing.plan.name}, free of charge#{" until #{ends}" if ends}"
    when :active then standing.plan.name
    when :grace then "#{standing.plan.name}. The last payment failed; everything works until #{ends}"
    when :trial then ends ? "Trial until #{ends}" : "Trial, not started yet"
    when :locked then "No active plan since #{ends}"
    end
  end

  def plan_limit(count, noun) = count ? pluralize(count, noun) : "Unlimited #{noun.pluralize}"
end
