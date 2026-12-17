require 'rails_helper'

RSpec.describe 'サービス終了ページ', type: :request do
  around do |example|
    orig = ENV['SERVICE_CLOSED']
    example.run
  ensure
    orig.nil? ? ENV.delete('SERVICE_CLOSED') : ENV['SERVICE_CLOSED'] = orig
  end

  context 'SERVICE_CLOSED=1 のとき' do
    before { ENV['SERVICE_CLOSED'] = '1' }

    it 'GET / は410のHTMLを返す' do
      get root_path
      expect(response).to have_http_status(:gone)
      expect(response.media_type).to eq('text/html')
      expect(response.body).to include('サービスを終了しました')
      expect(response.body).to include('Choose You は提供を終了しました。これまでご利用いただき、ありがとうございました。')
      expect(response.body).to include('aria-label="お辞儀"')
    end

    it 'GET /rooms/:id は410のHTMLを返す' do
      get '/rooms/abc123'
      expect(response).to have_http_status(:gone)
      expect(response.media_type).to eq('text/html')
    end

    it 'CSRF保護が有効でも POST /rooms は422ではなく410を返す' do
      orig = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = true
      begin
        post '/rooms', params: { owner_name: 'テスト' }
        expect(response).to have_http_status(:gone)
        expect(response.media_type).to eq('text/html')
      ensure
        ActionController::Base.allow_forgery_protection = orig
      end
    end

    it 'GET /rooms/:id/updates はJSON要求でも410のHTMLを返す' do
      get '/rooms/abc123/updates', headers: { 'Accept' => 'application/json' }
      expect(response).to have_http_status(:gone)
      expect(response.media_type).to eq('text/html')
      expect(response.body).to include('サービスを終了しました')
    end

    it 'POST /rooms/:id/select は410のHTMLを返す' do
      post '/rooms/abc123/select', params: { count: '1' }, as: :json
      expect(response).to have_http_status(:gone)
      expect(response.media_type).to eq('text/html')
    end

    it 'GET /up は200を返す' do
      get '/up'
      expect(response).to have_http_status(:ok)
    end
  end

  context 'SERVICE_CLOSED が未設定のとき' do
    before { ENV.delete('SERVICE_CLOSED') }

    it 'GET / は通常のページを返す' do
      get root_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include('部屋を作成')
      expect(response.body).not_to include('サービスを終了しました')
    end

    it 'GET /up は200を返す' do
      get '/up'
      expect(response).to have_http_status(:ok)
    end
  end
end
