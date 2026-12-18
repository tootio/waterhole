# Signs in an account for a bot, as its instance's own: the owner names the chat
# server, signs in there, comes back and confirms. Also signs one in again that
# lost its access (params[:account]).
#
# The chat process does the talking and keeps what it gets. Here is only, in the
# browser's session, which sign-in this browser is in the middle of.
class ChatLoginsController < ApplicationController
  include SetsUpChatBots

  # The form ends in a redirect to the chat server's login page: see
  # SessionsController. Development also allows a local one over plain http.
  content_security_policy do |policy|
    policy.form_action :self, :https, *("http://localhost:*" if Rails.env.development?)
  end

  before_action :require_instance_owner
  before_action :set_account, only: %i[new create]
  before_action :require_room_for_one_more, only: %i[new create], unless: -> { @account }
  before_action :set_login, only: %i[show callback password update destroy]

  # Each contacts a server the owner names.
  throttle to: 10, within: 3.minutes, name: "chat_login", by: -> { current_instance.id }, only: %i[create callback password update]

  # The page has to be loaded in full (see the view), and with it the flash.
  def new = (flash.keep if request.headers["X-Turbo-Request-Id"].present?)

  def create
    cancel_previous
    login = chat_process.begin_login(provider: @account&.provider || Chat::PROVIDERS.keys.first, server: params[:server].to_s.gsub(/[[:space:][:cntrl:]]/, "").first(255),
      redirect_uri: callback_url, account: @account&.remote_id)
    session[:chat_login] = login.slice("id", "state", "url", "expires_at").merge("account" => @account&.id)
    if login["method"] == "browser"
      redirect_to login["url"], allow_other_host: true
    else
      redirect_to chat_login_path
    end
  rescue Chat::Error => e
    @server = params[:server]
    flash.now[:alert] = chat_error(e)
    render :new, status: :unprocessable_entity
  end

  def callback
    expected = @login["state"].to_s
    unless expected.present? && ActiveSupport::SecurityUtils.secure_compare(params[:state].to_s, expected)
      return give_up("That sign-in didn't start here, or it took too long. Try again.")
    end

    answer = { code: params[:code].presence, token: params[:loginToken].presence }.compact
    return give_up("You were not signed in: the chat server sent you back without.") if answer.empty?

    finish(**answer)
  end

  # The sign-in is finished and wants confirming, or takes a password.
  def show; end

  # For servers without a login page of their own. It goes straight through.
  def password
    finish(user: params[:user].to_s.strip, password: params[:password].to_s)
  end

  # Confirmed: this is the account to use.
  def update
    account = chat_process.confirm_login(@login["id"])
    session.delete(:chat_login)
    if @account
      @account.signed_in_again!
      redirect_to chat_bots_path, notice: "#{@account.name} is signed in again."
    else
      account = current_instance.chat_accounts.create!(provider: Chat::PROVIDERS.keys.first, remote_id: account["id"], name: account["name"], server: account["server"])
      redirect_to new_chat_bot_path(account: account.id)
    end
  rescue Chat::Error => e
    give_up(chat_error(e))
  end

  def destroy
    cancel_previous
    redirect_to chat_bots_path, notice: "Cancelled. The account was not kept."
  end

  private

  def chat_process = @chat_process ||= ChatProcess.new

  def callback_url = "#{Waterhole::Deployment.base_url}#{callback_chat_login_path}"

  def set_account
    @account = current_instance.chat_accounts.find(params[:account]) if params[:account].present?
  end

  def set_login
    @login = session[:chat_login]
    unless @login && Time.zone.parse(@login["expires_at"].to_s)&.future?
      session.delete(:chat_login)
      return redirect_to(new_chat_login_path, alert: "This sign-in took too long. Try again.")
    end
    @account = current_instance.chat_accounts.find_by(id: @login["account"]) if @login["account"]
  end

  def finish(**answer)
    name = chat_process.finish_login(@login["id"], **answer)
    return redirect_to(chat_login_path, alert: "The chat server has not signed you in yet. Try again.") unless name

    # To confirm that it is the right one. Signing in again only works with the same.
    return update if @account

    session[:chat_login] = @login.except("state", "url").merge("name" => name)
    redirect_to chat_login_path
  rescue Chat::Error => e
    # A mistyped password is worth another try with the same sign-in.
    return redirect_to(chat_login_path, alert: chat_error(e)) if answer.key?(:password)

    give_up(chat_error(e))
  end

  def give_up(message)
    cancel_previous
    redirect_to new_chat_login_path(account: @login["account"]), alert: message
  end

  # Best effort: the chat process also drops it when it expires.
  def cancel_previous
    previous = session.delete(:chat_login) or return
    chat_process.cancel_login(previous["id"])
  rescue Chat::Error => e
    logger.warn("[waterhole] can't cancel a chat login: #{e.message}")
  end
end
