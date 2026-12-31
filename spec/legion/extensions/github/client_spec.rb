# frozen_string_literal: true

RSpec.describe Legion::Extensions::Github::Client do
  subject(:client) { described_class.new(token: 'test-token') }

  it 'stores configuration' do
    expect(client.opts[:token]).to eq('test-token')
    expect(client.opts[:api_url]).to eq('https://api.github.com')
  end

  it 'accepts a custom api_url' do
    custom = described_class.new(token: 'tok', api_url: 'https://github.example.com/api/v3')
    expect(custom.opts[:api_url]).to eq('https://github.example.com/api/v3')
  end

  it 'returns a Faraday connection' do
    expect(client.connection).to be_a(Faraday::Connection)
  end

  describe 'App runner inclusion' do
    it 'responds to generate_jwt' do
      expect(client).to respond_to(:generate_jwt)
    end

    it 'responds to create_installation_token' do
      expect(client).to respond_to(:create_installation_token)
    end

    it 'responds to verify_signature' do
      expect(client).to respond_to(:verify_signature)
    end

    it 'responds to generate_manifest' do
      expect(client).to respond_to(:generate_manifest)
    end
  end

  describe 'OAuth runner inclusion' do
    it 'responds to authorize_url' do
      expect(client).to respond_to(:authorize_url)
    end

    it 'responds to exchange_code' do
      expect(client).to respond_to(:exchange_code)
    end

    it 'responds to generate_pkce' do
      expect(client).to respond_to(:generate_pkce)
    end
  end
  describe '#pull_request_evidence' do
    let(:api_url) { 'https://api.github.com' }
    let(:reader) { described_class.new(token: 'synthetic-token', api_url: api_url) }
    let(:head) { 'a' * 40 }
    let(:requests) { [] }
    let(:run) do
      { id: 'check-1', __typename: 'CheckRun', status: 'COMPLETED', conclusion: 'FAILURE', isRequired: false,
                  checkSuite: { commit: { oid: head } } }
    end
    let(:thread) { { id: 'thread-1', isResolved: false, isOutdated: true } }
    let(:review) { { id: 'review-1', state: 'CHANGES_REQUESTED', commit: { oid: 'c' * 40 } } }
    let(:identity) do
      { id: 'PR-1', number: 42, headRefOid: head, baseRefName: 'main', baseRefOid: 'b' * 40, state: 'OPEN', isDraft: true,
        updatedAt: '2026-12-31T11:00:00Z', reviewDecision: nil, baseRepository: { id: 'REPO-1', nameWithOwner: 'example/project' },
        threadCount: { totalCount: 1 }, reviewCount: { totalCount: 1 },
        commits: { nodes: [{ commit: { oid: head, statusCheckRollup: { commit: { oid: head }, state: 'FAILURE',
                                                                   contextCount: { totalCount: 1 } } } }] } }
    end
    let(:page) { evidence_page(identity, checks: [run], threads: [thread], reviews: [review]) }
    let(:responses) { [identity, page, identity] }

    def connection_page(nodes, more: false, cursor: nil, total: nodes.size, **)
      { nodes: nodes, totalCount: total, pageInfo: { hasNextPage: more, endCursor: cursor } }
    end

    def evidence_page(source, checks:, threads:, reviews:, more: false, **)
      result = Legion::JSON.load(Legion::JSON.dump(source))
      result[:threads] = connection_page(threads, more: more, cursor: 'threads-next', total: source[:threadCount][:totalCount])
      result[:reviews] = connection_page(reviews, more: more, cursor: 'reviews-next', total: source[:reviewCount][:totalCount])
      rollup = result[:commits][:nodes].first[:commit][:statusCheckRollup]
      rollup[:contexts] = connection_page(checks, more: more, cursor: 'checks-next', total: rollup[:contextCount][:totalCount]) if rollup
      result
    end

    def read_evidence
      reader.pull_request_evidence(owner: 'example', repo: 'project', pull_number: 42, expected_head_sha: head)
    end

    before do
      allow(reader).to receive(:connection).and_wrap_original do |original, **options|
        connection = original.call(**options)
        connection.options.timeout = 7
        connection.adapter :test do |stubs|
          path = api_url.include?('/api/v3') ? '/api/graphql' : '/graphql'
          stubs.post(path) do |request|
            expect(request.request_headers['Authorization']).to eq('Bearer synthetic-token')
            expect(request.request.timeout).to eq(7)
            requests << Legion::JSON.load(request.body)
            item = responses.shift
            raise item if item.is_a?(Exception)

            status, body = item.is_a?(Array) ? item : [200, { data: { repository: { nameWithOwner: 'example/project', pullRequest: item } } }]
            [status, { 'Content-Type' => 'application/json' }, Legion::JSON.dump(body)]
          end
        end
        connection
      end
    end

    it 'returns native facts at the exact head without approval, actor identities or private content' do
      result = read_evidence
      expect(result).to include(success: true, complete: true, repository: 'example/project', pull_number: 42, head_sha: head,
                                draft: true, review_decision: nil, target: { repository: 'example/project', ref: 'main', sha: 'b' * 40 })
      expect(result[:checks][:contexts]).to eq([{ id: 'check-1', type: 'CheckRun', status: 'COMPLETED', conclusion: 'FAILURE',
                                                required: false, commit_sha: head }])
      expect(result[:review_threads]).to eq([{ id: 'thread-1', resolved: false, outdated: true }])
      expect(result[:latest_reviews]).to eq([{ id: 'review-1', state: 'CHANGES_REQUESTED', commit_sha: 'c' * 40 }])
      expect(result).not_to have_key(:approved)
      expect(requests.size).to eq(3)
      expect(requests[1][:variables][:pullId]).to eq('PR-1')
      expect(requests[1][:query]).to include('isRequired(pullRequestId: $pullId)')
      expect(requests.map { |request| request[:query] }.join).not_to match(/\b(?:author|login|body|title|comments)\b/)
    end

    it 'completes every connection and retains legacy statuses with native requiredness' do
      identity[:threadCount][:totalCount] = identity[:reviewCount][:totalCount] = 101
      identity[:commits][:nodes].first[:commit][:statusCheckRollup][:contextCount][:totalCount] = 101
      status = { id: 'status-1', __typename: 'StatusContext', state: 'PENDING', isRequired: true, commit: { oid: head } }
      first = evidence_page(identity, checks: Array.new(100) { |index| run.merge(id: "check-#{index}") },
                            threads: Array.new(100) { |index| thread.merge(id: "thread-#{index}") },
                            reviews: Array.new(100) { |index| review.merge(id: "review-#{index}") }, more: true)
      last = evidence_page(identity, checks: [status], threads: [thread.merge(id: 'thread-101', isResolved: true)], reviews: [review.merge(id: 'review-101')])
      responses.replace([identity, first, last, identity])
      result = read_evidence
      expect(result).to include(success: true, complete: true)
      expect(result[:checks][:contexts].last).to include(type: 'StatusContext', required: true, state: 'PENDING', commit_sha: head)
      expect(result[:checks][:contexts].size).to eq(101)
      expect(result[:review_threads].size).to eq(101)
      expect(result[:latest_reviews].size).to eq(101)
      expect(requests[2][:variables]).to include(checks: 'checks-next', threads: 'threads-next', reviews: 'reviews-next')
    end

    it 'keeps absent native review and check observations absent' do
      identity[:commits][:nodes].first[:commit][:statusCheckRollup] = nil
      expect(read_evidence).to include(success: true, checks: nil, review_decision: nil)
    end

    it 'refuses a wrong initial head and a changed closing head or target' do
      [identity.merge(headRefOid: 'd' * 40), identity.merge(baseRefOid: 'd' * 40)].each do |changed|
        responses.replace([identity, page, changed])
        expect(read_evidence).to include(success: false, complete: false)
      end
      responses.replace([identity.merge(headRefOid: 'd' * 40)])
      expect(read_evidence).to include(success: false, reason: :head_mismatch)
    end

    it 'refuses HTTP, GraphQL, partial and misattributed evidence without returning error bodies' do
      bad = Legion::JSON.load(Legion::JSON.dump(page))
      bad[:threads][:nodes] = []
      foreign = Legion::JSON.load(Legion::JSON.dump(page))
      foreign[:commits][:nodes].first[:commit][:statusCheckRollup][:contexts][:nodes].first[:checkSuite][:commit][:oid] = 'e' * 40
      [[403, { private_error: 'unneeded content' }], [200, { errors: [{ message: 'unneeded content' }] }], bad, foreign].each do |failure|
        responses.replace(failure.is_a?(Array) ? [failure] : [identity, failure, identity])
        result = read_evidence
        expect(result).to include(success: false, complete: false)
        expect(result.to_s).not_to include('unneeded content')
      end
    end

    it 'requires an immutable SHA before opening the native connection' do
      expect(reader).not_to receive(:connection)
      expect { reader.pull_request_evidence(owner: 'example', repo: 'project', pull_number: 42, expected_head_sha: 'main') }.to raise_error(ArgumentError)
    end

    it 'stops at the page bound and propagates native transport failures' do
      stub_const('Legion::Extensions::Github::Client::EVIDENCE_PAGE_LIMIT', 1)
      identity[:threadCount][:totalCount] = 2
      incomplete = evidence_page(identity, checks: [run], threads: [thread], reviews: [review])
      incomplete[:threads] = connection_page([thread], more: true, cursor: 'next', total: 2)
      responses.replace([identity, incomplete])
      expect(read_evidence).to include(success: false, reason: :pagination_limit)
      responses.replace([IOError.new('offline')])
      expect { read_evidence }.to raise_error(IOError, 'offline')
    end

    context 'with an Enterprise client' do
      let(:api_url) { 'https://github.example.com/api/v3' }

      it 'retains its endpoint, credentials and native client options' do
        expect(read_evidence).to include(success: true)
      end
    end
  end
end
