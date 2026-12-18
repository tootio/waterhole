# Chat bots, independent of the chat service.
#
#   Chat::Run               one round of a bot's work
#   Chat::Card              what it says about a request
#   Chat::Interaction       what someone did in the room, parsed
#   Chat::HandleInteraction what comes of it
#   Chat::ConnectRooms      how a bot gets its room
#   Chat::Adapter           what a bot needs from its chat service
#
# The communication itself is done by a process of its own (ChatProcess, chat/).
module Chat
  Error = Class.new(StandardError)
  # The service said no, or the room isn't one to post applicants' data in.
  # Trying again changes nothing; the message is for the owner.
  Refused = Class.new(Error)
  # The bot's account is of no use until someone signs it in again.
  SignedOut = Class.new(Refused)
  # Down, slow or making no sense. Try again later.
  Unavailable = Class.new(Error)
  # This one message is the problem, not the service: the next may well go.
  Unprocessable = Class.new(Unavailable)
  # Our own chat process isn't there, while it starts or restarts, for example.
  # Waiting longer spares no one, and asking is cheap, so bots ask again soon.
  ProcessMissing = Class.new(Unavailable)

  class RateLimited < Error
    attr_reader :retry_after

    def initialize(message = "The chat service asked us to slow down.", retry_after: nil)
      @retry_after = retry_after
      super(message)
    end
  end

  # As the chat process knows them, with what they are called.
  PROVIDERS = { "matrix" => "Matrix" }.freeze

  def self.bots_url = "#{Waterhole::Deployment.base_url}#{Rails.application.routes.url_helpers.chat_bots_path}"
end
