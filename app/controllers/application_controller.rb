class ApplicationController < ActionController::Base
  prepend_before_action :render_service_closed, if: :service_closed?

  # Only allow modern browsers supporting webp images, web push, badges, import maps, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  # CSRF protection with Render.com configuration
  protect_from_forgery with: :exception

  private

  def service_closed?
    ENV["SERVICE_CLOSED"] == "1"
  end

  def render_service_closed
    render "service_closed/show", layout: "application", formats: :html, status: :gone
  end
end
