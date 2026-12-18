module Chat
  # Something a person did in the room that is meant for the bot.
  #
  #   id      the message or reaction itself
  #   sender  their account, as the service names it
  #   action  "approve", "reject", "link", or "unclear": meant for the bot, but
  #           nothing it knows, such as another reaction to a card
  #   target  for a decision, the message it was made on
  #   code    for a link
  class Interaction < Data.define(:id, :sender, :action, :target, :code)
    LINK_COMMAND = /\A!?link\s+(\d+)-([0-9a-z]+)\z/i
    DECISIONS = { "approve" => "approve", "accept" => "approve", "reject" => "reject" }.freeze

    def initialize(id:, sender:, action:, target: nil, code: nil) = super

    # Only a message that is exactly a command: people also talk in there, and
    # "don't approve yet" must not approve.
    def self.from_text(text, id:, sender:, target:)
      text = text.to_s.strip
      if (link = text.match(LINK_COMMAND))
        new(id:, sender:, action: "link", code: [ link[1].to_i, link[2] ])
      elsif target && (action = DECISIONS[text.downcase])
        new(id:, sender:, action:, target:)
      end
    end

    def link? = action == "link"
    def unclear? = action == "unclear"
  end
end
