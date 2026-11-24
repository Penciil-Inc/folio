# Creates (or finds) the Penciil service AdminUser in Folio and prints a fresh
# API key for it. Penciil stores that key and sends it as
#   Authorization: MarkUsAuth <key>
#
# There is no API for this -- MarkUs only lets a user reset their own key
# through the web UI -- so the first key has to be minted here.
#
#   docker compose run --rm -T --no-deps --entrypoint bash rails \
#     -c 'bundle exec rails runner penciil/scripts/mint_service_api_key.rb'
#
# Re-running rotates the key. The old one stops working immediately.

USER_NAME = ENV.fetch('PENCIIL_SERVICE_USER', 'penciil-svc')

first_name = ENV.fetch('PENCIIL_SERVICE_FIRST_NAME', 'Penciil')
last_name  = ENV.fetch('PENCIIL_SERVICE_LAST_NAME', 'Service')

user = AdminUser.find_or_initialize_by(user_name: USER_NAME)
user.first_name = first_name
user.last_name  = last_name
# User#set_display_name runs after_initialize, so on a new record it has already
# run against nil names and left display_name blank. Set it ourselves.
user.display_name = "#{first_name} #{last_name}"

begin
  user.save!
rescue ActiveRecord::RecordInvalid => e
  warn "Could not save #{USER_NAME}: #{e.message}"
  exit 1
end

user.reset_api_key
user.reload

puts "user_name=#{user.user_name}"
puts "type=#{user.type}"
puts "api_key=#{user.api_key}"
