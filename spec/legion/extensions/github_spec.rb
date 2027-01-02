# frozen_string_literal: true

RSpec.describe Legion::Extensions::Github do
  it 'has a version number' do
    expect(Legion::Extensions::Github::VERSION).not_to be_nil
  end

  it 'defines the Client class' do
    expect(Legion::Extensions::Github::Client).to be_a(Class)
  end

  it 'registers standalone SDK defaults and preserves explicit native overrides' do
    helper = Object.new.extend(Legion::Extensions::Github::Helpers::Cache)
    client = Object.new.extend(Legion::Extensions::Github::Helpers::Client)
    expect(helper.github_ttl_for('github:repo:example/widgets:pulls:1')).to eq(60)
    Legion::Settings.with_overlay(github: { credential_fallback: false, cache: { ttls: { pull_request: 7 } } }) do
      expect(client.credential_fallback?).to be(false)
      expect(helper.github_ttl_for('github:repo:example/widgets:pulls:1')).to eq(7)
    end
  end

  it 'treats an invalid cached expiry as unavailable without querying credentials' do
    helper = Object.new.extend(Legion::Extensions::Github::Helpers::TokenCache)
    allow(helper).to receive(:token_cache_read).and_return(token: 'example-token', expires_at: 'not-a-timestamp')
    expect(helper.fetch_token(auth_type: :pat)).to be_nil
  end

  it 'keeps runtime credential failures visible while propagating programming faults' do
    helper = Object.new.extend(Legion::Extensions::Github::Helpers::ScopeRegistry)
    allow(helper).to receive(:vault_get).and_raise(IOError, 'credential service unavailable')
    expect(helper.safe_vault_get('token')).to be_nil
    allow(helper).to receive(:vault_get).and_raise(NoMethodError, 'broken credential adapter')
    expect { helper.safe_vault_get('token') }.to raise_error(NoMethodError, /broken credential adapter/)
  end
end
