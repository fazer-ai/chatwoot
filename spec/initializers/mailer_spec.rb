require 'rails_helper'

# The test environment always delivers with :test (config/environments/test.rb). The mailer
# initializer runs after it and picks the production delivery method from SMTP_ADDRESS and
# RESEND_API_KEY, so it must leave the test environment alone: with SMTP_ADDRESS blank it used to
# switch tests to sendmail, which a spec calling `deliver_now` outside a mailer example group (whose
# own setup puts :test back) only survived on a machine that has /usr/sbin/sendmail (#1122).
# rubocop:disable RSpec/DescribeClass -- the subject is config/initializers/mailer.rb, which defines no class.
RSpec.describe 'config/initializers/mailer.rb' do
  let(:initializer) { Rails.root.join('config/initializers/mailer.rb') }

  # Loading the initializer again rewrites the mailer configuration, so every key it sets is put
  # back afterwards for the specs that run next.
  def delivery_method_with(env)
    saved = Rails.application.config.action_mailer.to_h.slice(:delivery_method, :smtp_settings, :default_url_options)
    with_modified_env(env) { load initializer }
    Rails.application.config.action_mailer.delivery_method
  ensure
    saved.each { |key, value| Rails.application.config.action_mailer[key] = value }
  end

  it 'boots the test environment delivering with :test' do
    expect(ActionMailer::Base.delivery_method).to eq(:test)
  end

  it 'keeps :test with no SMTP server and no Resend key' do
    expect(delivery_method_with(SMTP_ADDRESS: '', RESEND_API_KEY: '')).to eq(:test)
  end

  it 'keeps :test with an SMTP server configured' do
    expect(delivery_method_with(SMTP_ADDRESS: 'smtp.example.com', RESEND_API_KEY: '')).to eq(:test)
  end

  it 'keeps :test with a Resend key configured' do
    expect(delivery_method_with(SMTP_ADDRESS: '', RESEND_API_KEY: 're_test_key')).to eq(:test)
  end

  it 'records a mail delivered with deliver_now outside a mailer spec' do
    mail = ActionMailer::Base.mail(from: 'from@example.com', to: 'to@example.com', subject: 'Teste', body: 'Corpo') # rubocop:disable Rails/I18nLocaleTexts

    expect { mail.deliver_now }.to change { ActionMailer::Base.deliveries.size }.by(1)
  end
end
# rubocop:enable RSpec/DescribeClass
