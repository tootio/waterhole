# The instance's chat bots. Every moderator sees them, and links their own chat
# account (ChatLinksController); setting one up is for the owner.
#
# That goes: which account (here, or ChatLoginsController), what its cards show,
# and which room.
class ChatBotsController < ApplicationController
  include SetsUpChatBots

  # As long as the chat process accepts invitations for it.
  CONNECT_CODE_TTL = 15.minutes

  before_action :require_instance_owner, except: :index
  before_action :set_chat_bot, except: %i[index new create]
  before_action :require_room_for_one_more, only: %i[new create]

  # These contact the chat server.
  throttle to: 10, within: 1.minute, name: "chat_bot_change",
    by: -> { current_instance.id }, only: %i[create connect check resume]

  def index
    @chat_bots = current_instance.chat_bots.includes(:identities, :chat_account).order(:name, :id)
  end

  # First which account, then the rest.
  def new
    accounts = ChatAccount.usable_by(current_instance).signed_in
    if params[:account]
      @chat_bot = current_instance.chat_bots.new(chat_account: accounts.find(params[:account]))
    elsif accounts.none?
      redirect_to new_chat_login_path
    else
      @shared, @own = accounts.order(:name).partition(&:shared?)
      render :choose
    end
  end

  def create
    account = ChatAccount.usable_by(current_instance).find(params[:account])
    @chat_bot = current_instance.chat_bots.new(**bot_params, chat_account: account)

    # One at a time, or two at once would both find there are few enough.
    if current_instance.with_lock { @chat_bot.save }
      issue_connect_code
      redirect_to room_chat_bot_path(@chat_bot)
    else
      render :new, status: :unprocessable_entity
    end
  end

  def room
    @code = helpers.pending_connect_code(@chat_bot)
  end

  def connect
    return redirect_to(room_chat_bot_path(@chat_bot)) if @chat_bot.connected?

    issue_connect_code
    redirect_to room_chat_bot_path(@chat_bot)
  end

  def edit; end

  def update
    if @chat_bot.update(bot_params)
      redirect_to chat_bots_path, notice: "Bot updated."
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @chat_bot.destroy!
    redirect_to chat_bots_path, notice: "Bot removed.#{" Its messages are still in the room." if @chat_bot.connected?}"
  end

  # Says hello in the room.
  def check
    if works?(saying: "Hello from Waterhole: this bot works.")
      redirect_to chat_bots_path, notice: "It works: there is a new message in the room."
    else
      redirect_to chat_bots_path, alert: @chat_bot.errors.full_messages.to_sentence
    end
  end

  def pause
    @chat_bot.update!(enabled: false, consecutive_failures: 0, next_run_at: nil, last_error: nil, last_error_at: nil)
    redirect_to chat_bots_path, notice: "Bot paused."
  end

  def resume
    @chat_bot.start_afresh
    return redirect_to(chat_bots_path, alert: @chat_bot.errors.full_messages.to_sentence) unless works?

    @chat_bot.update!(enabled: true)
    redirect_to chat_bots_path, notice: "Bot resumed. Registrations from before now are only in the queue."
  end

  private

  def set_chat_bot
    @chat_bot = current_instance.chat_bots.find(params[:id])
  end

  # A code only counts once the bot also accepts the invitation that comes before.
  def issue_connect_code
    ChatProcess.new.expect_invitations(@chat_bot.chat_account.remote_id, CONNECT_CODE_TTL.from_now)
    identity = @chat_bot.identities.find_or_create_by!(moderator: current_moderator)
    session[:chat_links] = session[:chat_links].to_h.merge(@chat_bot.id.to_s => identity.issue_code!(valid_for: CONNECT_CODE_TTL))
  rescue Chat::SignedOut => e
    @chat_bot.chat_account.signed_out!
    flash[:alert] = chat_error(e)
  rescue Chat::Error => e
    flash[:alert] = chat_error(e)
  end

  def works?(saying: nil)
    adapter = @chat_bot.adapter
    adapter.verify!
    # From here on. Its first round is seconds away, and a code to link an
    # account may be posted before that.
    @chat_bot.cursor ||= adapter.poll(nil).last
    adapter.announce(saying, key: "check-#{SecureRandom.hex(8)}") if saying
    true
  rescue Chat::Error => e
    @chat_bot.errors.add(:base, chat_error(e))
    false
  end

  def bot_params
    attributes = params.expect(chat_bot: [ :name, card_fields: [] ])
    # The checkboxes' hidden field sends an empty one.
    attributes[:card_fields] = Array(attributes[:card_fields]).compact_blank
    attributes.to_h.symbolize_keys
  end
end
