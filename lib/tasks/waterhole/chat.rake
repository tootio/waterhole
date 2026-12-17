require "io/console"

namespace :waterhole do
  # The chat bot account that every instance here can use. Optional: without one,
  # each owner signs in an account of their own.
  namespace :chat do
    desc "Sign in the shared chat bot, or sign it in again: rake 'waterhole:chat:login[example.org]'"
    task :login, [ :server ] => :environment do |_, args|
      abort "Chat bots are off. Set WATERHOLE_CHAT_BOTS first." unless Waterhole::Deployment.chat_bots_enabled?

      process = ChatProcess.new
      provider = Chat::PROVIDERS.keys.first
      ask = ->(question) { print question; $stdin.gets.to_s.strip }

      # Only the same account again: the owners' rooms are its rooms.
      account = ChatAccount.shared.find_by(provider:)
      if account
        puts "The shared bot is #{account.name}. This signs it in again, and only that account will do."
        puts "To use another one, run waterhole:chat:logout first."
      else
        puts "Use an account made only for the bot, best on your own homeserver: others limit how fast it may post,"
        puts "and it posts for everyone here."
        server = args[:server].presence || ask.("Its homeserver (example.org): ")
      end

      login = process.begin_login(provider:, server:, account: account&.remote_id)
      begin
        if login["method"] == "device"
          puts "", "Open #{login["url"]}", "and sign in as the bot. If it asks for a code, it is #{login["code"]}.", ""
          # Now, also where this isn't a terminal: we wait for what it asks for.
          $stdout.flush
          name = nil
          until (name = process.finish_login(login["id"]))
            abort "That took too long. Run this again." if Time.zone.parse(login["expires_at"]).past?
            sleep 3
          end
        else
          user = account&.name || ask.("The bot's username: ")
          password = $stdin.getpass("Its password (passed on once, and not kept): ")
          name = process.finish_login(login["id"], user:, password:)
        end

        unless account || ask.("Use #{name} as the bot everyone here can use? [y/N] ").match?(/\Ay(es)?\z/i)
          process.cancel_login(login["id"])
          abort "Signed out again. Nothing changed."
        end

        info = process.confirm_login(login["id"])
      rescue Interrupt
        process.cancel_login(login["id"])
        abort "\nCancelled."
      end

      if account
        account.signed_in_again!
        puts "#{account.name} is signed in again, and its bots go on."
      else
        ChatAccount.create!(provider:, remote_id: info["id"], name: info["name"], server: info["server"])
        puts "Done. Owners can now use #{info["name"]}."
      end
    rescue Chat::Error => e
      abort e.message
    end

    desc "Show whether the chat process runs, and the shared chat bot"
    task status: :environment do
      process = ChatProcess.new
      process.health
      puts "The chat process is running."
      if (account = ChatAccount.shared.first)
        account.refresh!
        puts "Shared bot: #{account.name}, #{account.signed_out? ? "signed out -- run waterhole:chat:login" : "signed in"}"
        puts "Used by #{account.chat_bots.distinct.count(:instance_id)} instance(s), in #{account.chat_bots.where.not(channel_id: nil).count} room(s)."
      else
        puts "No shared bot. Owners sign in accounts of their own."
      end
      own = ChatAccount.where.not(instance_id: nil)
      puts "Instances' own accounts: #{own.count}, #{own.signed_in.count} of them signed in."
    rescue Chat::Error => e
      abort e.message
    end

    desc "Sign out the shared chat bot and remove it from everyone's rooms"
    task logout: :environment do
      account = ChatAccount.shared.first or abort "There is no shared bot."
      bots = account.chat_bots.count
      puts "This removes #{account.name} and the #{bots} bot(s) that use it. What they posted stays in the rooms, and Waterhole"
      puts "can't delete it any more. Their owners have to set them up again."
      print "Go ahead? [y/N] "
      abort "Nothing changed." unless $stdin.gets.to_s.strip.match?(/\Ay(es)?\z/i)

      begin
        ChatProcess.new.remove_account(account.remote_id)
      rescue Chat::Error => e
        # It finds out by itself what is gone here (DispatchChatBotsJob).
        puts "#{e.message} It signs the account out once it can."
      end
      account.destroy!
      puts "Signed out."
    end
  end
end
