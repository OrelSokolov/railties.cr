# CRails.event — Rails 8.1 `Rails.event` port on top of
# ActiveSupport::EventReporter: the accessor is the shared reporter,
# events notified from a controller reach subscribers with the request's
# context/tags, and the dispatcher clears the fiber-local context before
# every request (no leak between requests on a reused fiber).
require "spec"
require "../src/railties_cr"

class EventSpecSubscriber
  include ActiveSupport::EventSubscriber
  property events : Array(ActiveSupport::Event) = [] of ActiveSupport::Event

  def emit(event : ActiveSupport::Event) : Nil
    @events << event
  end
end

class EventSpecController < ActionController::Base
  # Emits with request context and a tag — the Rails 8.1 controller shape.
  def seen
    CRails.event.set_context(request_id: "req-1")
    CRails.event.notify("request.seen", path: request.path)
    CRails.event.tagged("spec") { CRails.event.notify("request.tagged") }
    render plain: "ok"
  end

  # Emits without setting anything: whatever context the previous request
  # left behind must NOT be here.
  def plain
    CRails.event.notify("request.plain")
    render plain: "ok"
  end
end

APP_EVENT = CRails::Application.new.tap do |app|
  app.routes.draw do
    get "/seen",  to: "event_spec#seen"
    get "/plain", to: "event_spec#plain"
  end
end

describe "CRails.event (rails 8.1 Rails.event)" do
  it "is the application's shared event reporter" do
    CRails.event.should be(ActiveSupport.event_reporter)
  end

  it "delivers events notified in a controller with context and tags" do
    subscriber = EventSpecSubscriber.new
    CRails.event.subscribe(subscriber)
    session = ActionDispatch::IntegrationSession.new(APP_EVENT)
    begin
      session.get "/seen"
      session.response.not_nil!.status_code.should eq(200)
      subscriber.events.map(&.name).should eq(["request.seen", "request.tagged"])
      subscriber.events[0].payload["path"].should eq("/seen")
      subscriber.events[0].context["request_id"].should eq("req-1")
      subscriber.events[1].tags["spec"].should be_true
      subscriber.events[1].context["request_id"].should eq("req-1")
    ensure
      CRails.event.unsubscribe(subscriber)
    end
  end

  it "clears the event context before every request" do
    subscriber = EventSpecSubscriber.new
    CRails.event.subscribe(subscriber)
    session = ActionDispatch::IntegrationSession.new(APP_EVENT)
    begin
      # Left over from the previous request on this fiber (or set by
      # anything else): the dispatcher must clear it before dispatch.
      CRails.event.set_context(request_id: "stale")
      CRails.event.context["request_id"].should eq("stale")
      session.get "/plain"
      subscriber.events.size.should eq(1)
      subscriber.events.first.context.should be_empty
    ensure
      CRails.event.unsubscribe(subscriber)
      CRails.event.clear_context
    end
  end

  it "initialize! enables debug events in local environments only" do
    APP_EVENT.initialize!
    ActiveSupport.event_reporter.debug_mode.should eq(CRails.env.local?)
  end
end
